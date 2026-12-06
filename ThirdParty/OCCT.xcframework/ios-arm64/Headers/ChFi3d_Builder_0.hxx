// Created on: 1994-03-24
// Created by: Isabelle GRIGNON
// Copyright (c) 1994-1999 Matra Datavision
// Copyright (c) 1999-2014 OPEN CASCADE SAS
//
// This file is part of Open CASCADE Technology software library.
//
// This library is free software; you can redistribute it and/or modify it under
// the terms of the GNU Lesser General Public License version 2.1 as published
// by the Free Software Foundation, with special exception defined in the file
// OCCT_LGPL_EXCEPTION.txt. Consult the file LICENSE_LGPL_21.txt included in OCCT
// distribution for complete text of the license and disclaimer of any warranty.
//
// Alternatively, this file may be used under the terms of Open CASCADE
// commercial license or contractual agreement.

#ifndef ChFi3d_Builder_0_HeaderFile
#define ChFi3d_Builder_0_HeaderFile

#include <TopOpeBRepDS_SurfaceCurveInterference.hxx>
#include <TopOpeBRepDS_CurvePointInterference.hxx>
#include <TopOpeBRepDS_DataStructure.hxx>
#include <BRepBlend_Extremity.hxx>
#include <ChFiDS_Stripe.hxx>
#include <ChFiDS_SurfData.hxx>
#include <ChFiDS_Spine.hxx>
#include <ChFiDS_ElSpine.hxx>
#include <ChFiDS_CommonPoint.hxx>
#include <ChFiDS_Regul.hxx>
#include <NCollection_List.hxx>
#include <NCollection_Sequence.hxx>
#include <ChFiDS_FaceInterference.hxx>
#include <ChFiDS_Map.hxx>
#include <TopoDS_Face.hxx>
#include <TopoDS_Vertex.hxx>
#include <TopAbs_Orientation.hxx>
#include <TopoDS_Shape.hxx>
#include <IntSurf_TypeTrans.hxx>
#include <GeomFill_BoundWithSurf.hxx>
#include <Geom2d_Curve.hxx>
#include <Geom_Curve.hxx>
#include <Geom_TrimmedCurve.hxx>
#include <Geom_Surface.hxx>
#include <Geom_BezierCurve.hxx>
#include <Geom_Circle.hxx>
#include <GeomAdaptor_Surface.hxx>
#include <BRepAdaptor_Surface.hxx>
#include <Adaptor3d_Curve.hxx>
#include <Adaptor3d_Surface.hxx>
#include <Bnd_Box.hxx>
#include <GeomAbs_Shape.hxx>
#include <gp_Pnt.hxx>
#include <NCollection_Array1.hxx>
#include <Standard_ConstructionError.hxx>
#include <Standard_ErrorHandler.hxx>
#include <Standard_Failure.hxx>
#include <Standard_NotImplemented.hxx>
#include <StdFail_NotDone.hxx>

#include <typeinfo>
#ifdef OCCT_DEBUG
  #include <OSD_Chronometer.hxx>
extern OSD_Chronometer simul, elspine, chemine;
#endif

//! Whether theFailure is one with which OCCT's fillet reports a computation it cannot make:
//! a Standard_Failure thrown as such (a walk or an approximation that fails, "Failed
//! processing"), StdFail_NotDone, Standard_ConstructionError or Standard_NotImplemented. Any
//! other class (an index out of range, a null object, a signal caught as an exception) is a
//! broken invariant, which a handler of the port's patches rethrows (mitcad#1986).
inline bool ChFi3d_IsComputationFailure(const Standard_Failure& theFailure)
{
  return typeid(theFailure) == typeid(Standard_Failure)
         || dynamic_cast<const StdFail_NotDone*>(&theFailure) != nullptr
         || dynamic_cast<const Standard_ConstructionError*>(&theFailure) != nullptr
         || dynamic_cast<const Standard_NotImplemented*>(&theFailure) != nullptr;
}

//! The value of theComputation, or theOtherwise where OCCT reports that it
//! cannot be computed (ChFi3d_IsComputationFailure); any other failure (a
//! broken invariant, a signal) is rethrown. For one candidate of a pass
//! whose other candidates go on (mitcad#1986).
template <typename Computation, typename T>
T ChFi3d_Computed(Computation&& theComputation, const T& theOtherwise)
{
  try
  {
    OCC_CATCH_SIGNALS
    return theComputation();
  }
  catch (Standard_Failure const& anException)
  {
    if (!ChFi3d_IsComputationFailure(anException))
    {
      throw;
    }
    return theOtherwise;
  }
}

//! The state of some stripes before a step that changes them in place (their
//! own fields, their SurfData and those SurfData's contents, their spines'
//! states at the ends and error status), so that a step
//! that fails part of the way through puts them back as they were
//! (mitcad#1986). The data structure's curves and points the step added are
//! left: no interference refers to them.
class ChFi3d_StripesState
{
public:
  void Save(const occ::handle<ChFiDS_Stripe>& theStripe)
  {
    if (theStripe.IsNull())
    {
      return;
    }
    Entry anEntry;
    anEntry.Stripe = theStripe;
    anEntry.Copy   = new ChFiDS_Stripe();
    *anEntry.Copy  = *theStripe;
    if (!theStripe->Spine().IsNull())
    {
      anEntry.FirstState = theStripe->Spine()->FirstStatus();
      anEntry.LastState  = theStripe->Spine()->LastStatus();
      anEntry.Error      = theStripe->Spine()->ErrorStatus();
    }
    if (!theStripe->SetOfSurfData().IsNull())
    {
      for (int i = 1; i <= theStripe->SetOfSurfData()->Length(); i++)
      {
        const occ::handle<ChFiDS_SurfData>& aData = theStripe->SetOfSurfData()->Value(i);
        occ::handle<ChFiDS_SurfData>        aCopy = new ChFiDS_SurfData();
        *aCopy                                    = *aData;
        anEntry.Data.Append(aData);
        anEntry.DataCopies.Append(aCopy);
      }
    }
    myEntries.Append(anEntry);
  }

  void Restore() const
  {
    for (NCollection_List<Entry>::Iterator it(myEntries); it.More(); it.Next())
    {
      const Entry& anEntry = it.Value();
      // (The stripe's own fields, its sequence object the one it had, which
      // holds its own SurfData again.)
      *anEntry.Stripe = *anEntry.Copy;
      if (!anEntry.Stripe->Spine().IsNull())
      {
        anEntry.Stripe->Spine()->SetFirstStatus(anEntry.FirstState);
        anEntry.Stripe->Spine()->SetLastStatus(anEntry.LastState);
        anEntry.Stripe->Spine()->SetErrorStatus(anEntry.Error);
      }
      const occ::handle<NCollection_HSequence<occ::handle<ChFiDS_SurfData>>>& aSeq =
        anEntry.Copy->SetOfSurfData();
      if (aSeq.IsNull())
      {
        continue;
      }
      NCollection_Sequence<occ::handle<ChFiDS_SurfData>>& aData = aSeq->ChangeSequence();
      aData.Clear();
      NCollection_Sequence<occ::handle<ChFiDS_SurfData>>::Iterator itC(anEntry.DataCopies);
      for (NCollection_Sequence<occ::handle<ChFiDS_SurfData>>::Iterator itD(anEntry.Data); itD.More();
           itD.Next(), itC.Next())
      {
        *itD.Value() = *itC.Value();
        aData.Append(itD.Value());
      }
    }
  }

private:
  struct Entry
  {
    occ::handle<ChFiDS_Stripe>                         Stripe;
    occ::handle<ChFiDS_Stripe>                         Copy;
    NCollection_Sequence<occ::handle<ChFiDS_SurfData>> Data;
    NCollection_Sequence<occ::handle<ChFiDS_SurfData>> DataCopies;
    ChFiDS_State                                       FirstState = ChFiDS_OnSame;
    ChFiDS_State                                       LastState  = ChFiDS_OnSame;
    ChFiDS_ErrorStatus                                 Error      = ChFiDS_Ok;
  };

  NCollection_List<Entry> myEntries;
};

double ChFi3d_InPeriod(const double U, const double UFirst, const double ULast, const double Eps);

void ChFi3d_Boite(const gp_Pnt2d& p1,
                  const gp_Pnt2d& p2,
                  double&         mu,
                  double&         Mu,
                  double&         mv,
                  double&         Mv);

void ChFi3d_Boite(const gp_Pnt2d& p1,
                  const gp_Pnt2d& p2,
                  const gp_Pnt2d& p3,
                  const gp_Pnt2d& p4,
                  double&         Du,
                  double&         Dv,
                  double&         mu,
                  double&         Mu,
                  double&         mv,
                  double&         Mv);

void ChFi3d_SetPointTolerance(TopOpeBRepDS_DataStructure& DStr, const Bnd_Box& box, const int IP);

void ChFi3d_EnlargeBox(const occ::handle<Geom_Curve>& C,
                       const double                   wd,
                       const double                   wf,
                       Bnd_Box&                       box1,
                       Bnd_Box&                       box2);

void ChFi3d_EnlargeBox(const occ::handle<Adaptor3d_Surface>& S,
                       const occ::handle<Geom2d_Curve>&      PC,
                       const double                          wd,
                       const double                          wf,
                       Bnd_Box&                              box1,
                       Bnd_Box&                              box2);

void ChFi3d_EnlargeBox(const TopoDS_Edge&                    E,
                       const NCollection_List<TopoDS_Shape>& LF,
                       const double                          w,
                       Bnd_Box&                              box);

void ChFi3d_EnlargeBox(TopOpeBRepDS_DataStructure&         DStr,
                       const occ::handle<ChFiDS_Stripe>&   st,
                       const occ::handle<ChFiDS_SurfData>& sd,
                       Bnd_Box&                            b1,
                       Bnd_Box&                            b2,
                       const bool                          isfirst);

GeomAbs_Shape ChFi3d_evalconti(const TopoDS_Edge& E, const TopoDS_Face& F1, const TopoDS_Face& F2);

void ChFi3d_conexfaces(const TopoDS_Edge& E,
                       TopoDS_Face&       F1,
                       TopoDS_Face&       F2,
                       const ChFiDS_Map&  EFMap);

ChFiDS_State ChFi3d_EdgeState(TopoDS_Edge* E, const ChFiDS_Map& EFMap);

bool ChFi3d_KParticular(const occ::handle<ChFiDS_Spine>& Spine,
                        const int                        IE,
                        const BRepAdaptor_Surface&       S1,
                        const BRepAdaptor_Surface&       S2);

void ChFi3d_BoundFac(BRepAdaptor_Surface& S,
                     const double         umin,
                     const double         umax,
                     const double         vmin,
                     const double         vmax,
                     const bool           checknaturalbounds = true);

void ChFi3d_BoundSrf(GeomAdaptor_Surface& S,
                     const double         umin,
                     const double         umax,
                     const double         vmin,
                     const double         vmax,
                     const bool           checknaturalbounds = true);

bool ChFi3d_InterPlaneEdge(const occ::handle<Adaptor3d_Surface>& Plan,
                           const occ::handle<Adaptor3d_Curve>&   C,
                           double&                               W,
                           const bool                            Sens,
                           const double                          tolc);

void ChFi3d_ExtrSpineCarac(const TopOpeBRepDS_DataStructure& DStr,
                           const occ::handle<ChFiDS_Stripe>& cd,
                           const int                         i,
                           const double                      p,
                           const int                         jf,
                           const int                         sens,
                           gp_Pnt&                           P,
                           gp_Vec&                           V,
                           double&                           R);

occ::handle<Geom_Circle> ChFi3d_CircularSpine(double&       WFirst,
                                              double&       WLast,
                                              const gp_Pnt& Pdeb,
                                              const gp_Vec& Vdeb,
                                              const gp_Pnt& Pfin,
                                              const gp_Vec& Vfin,
                                              const double  rad);

occ::handle<Geom_BezierCurve> ChFi3d_Spine(const gp_Pnt& pd,
                                           gp_Vec&       vd,
                                           const gp_Pnt& pf,
                                           gp_Vec&       vf,
                                           const double  R);

occ::handle<GeomFill_Boundary> ChFi3d_mkbound(const occ::handle<Adaptor3d_Surface>& Fac,
                                              occ::handle<Geom2d_Curve>&            curv,
                                              const int                             sens1,
                                              const gp_Pnt2d&                       pfac1,
                                              const gp_Vec2d&                       vfac1,
                                              const int                             sens2,
                                              const gp_Pnt2d&                       pfac2,
                                              const gp_Vec2d&                       vfac2,
                                              const double                          t3d,
                                              const double                          ta);

occ::handle<GeomFill_Boundary> ChFi3d_mkbound(const occ::handle<Adaptor3d_Surface>& Surf,
                                              occ::handle<Geom2d_Curve>&            curv,
                                              const int                             sens1,
                                              const gp_Pnt2d&                       p1,
                                              gp_Vec&                               v1,
                                              const int                             sens2,
                                              const gp_Pnt2d&                       p2,
                                              gp_Vec&                               v2,
                                              const double                          t3d,
                                              const double                          ta);

occ::handle<GeomFill_Boundary> ChFi3d_mkbound(const occ::handle<Geom_Surface>& s,
                                              const gp_Pnt2d&                  p1,
                                              const gp_Pnt2d&                  p2,
                                              const double                     t3d,
                                              const double                     ta,
                                              const bool isfreeboundary = false);

occ::handle<GeomFill_Boundary> ChFi3d_mkbound(const occ::handle<Adaptor3d_Surface>& HS,
                                              const gp_Pnt2d&                       p1,
                                              const gp_Pnt2d&                       p2,
                                              const double                          t3d,
                                              const double                          ta,
                                              const bool isfreeboundary = false);

occ::handle<GeomFill_Boundary> ChFi3d_mkbound(const occ::handle<Adaptor3d_Surface>& HS,
                                              const occ::handle<Geom2d_Curve>&      curv,
                                              const double                          t3d,
                                              const double                          ta,
                                              const bool isfreeboundary = false);

occ::handle<GeomFill_Boundary> ChFi3d_mkbound(const occ::handle<Adaptor3d_Surface>& Fac,
                                              occ::handle<Geom2d_Curve>&            curv,
                                              const gp_Pnt2d&                       p1,
                                              const gp_Pnt2d&                       p2,
                                              const double                          t3d,
                                              const double                          ta,
                                              const bool isfreeboundary = false);

void ChFi3d_Coefficient(const gp_Vec& V3d,
                        const gp_Vec& D1u,
                        const gp_Vec& D1v,
                        double&       DU,
                        double&       DV);

occ::handle<Geom2d_Curve> ChFi3d_BuildPCurve(const gp_Pnt2d& p1,
                                             gp_Dir2d&       d1,
                                             const gp_Pnt2d& p2,
                                             gp_Dir2d&       d2,
                                             const bool      redresse = true);

occ::handle<Geom2d_Curve> ChFi3d_BuildPCurve(const occ::handle<Adaptor3d_Surface>& Surf,
                                             const gp_Pnt2d&                       p1,
                                             const gp_Vec&                         v1,
                                             const gp_Pnt2d&                       p2,
                                             const gp_Vec&                         v2,
                                             const bool redresse = false);

occ::handle<Geom2d_Curve> ChFi3d_BuildPCurve(const occ::handle<Adaptor3d_Surface>& Surf,
                                             const gp_Pnt2d&                       p1,
                                             const gp_Vec2d&                       v1,
                                             const gp_Pnt2d&                       p2,
                                             const gp_Vec2d&                       v2,
                                             const bool redresse = false);

bool ChFi3d_CheckSameParameter(const occ::handle<Adaptor3d_Curve>&   C3d,
                               occ::handle<Geom2d_Curve>&            Pcurv,
                               const occ::handle<Adaptor3d_Surface>& S,
                               const double                          tol3d,
                               double&                               tolreached);

bool ChFi3d_SameParameter(const occ::handle<Adaptor3d_Curve>&   C3d,
                          occ::handle<Geom2d_Curve>&            Pcurv,
                          const occ::handle<Adaptor3d_Surface>& S,
                          const double                          tol3d,
                          double&                               tolreached);

bool ChFi3d_SameParameter(const occ::handle<Geom_Curve>&   C3d,
                          occ::handle<Geom2d_Curve>&       Pcurv,
                          const occ::handle<Geom_Surface>& S,
                          const double                     Pardeb,
                          const double                     Parfin,
                          const double                     tol3d,
                          double&                          tolreached);

void ChFi3d_ComputePCurv(const occ::handle<Geom_Curve>&   C3d,
                         const gp_Pnt2d&                  UV1,
                         const gp_Pnt2d&                  UV2,
                         occ::handle<Geom2d_Curve>&       Pcurv,
                         const occ::handle<Geom_Surface>& S,
                         const double                     Pardeb,
                         const double                     Parfin,
                         const double                     tol3d,
                         double&                          tolreached,
                         const bool                       reverse = false);

void ChFi3d_ComputePCurv(const occ::handle<Adaptor3d_Curve>&   C3d,
                         const gp_Pnt2d&                       UV1,
                         const gp_Pnt2d&                       UV2,
                         occ::handle<Geom2d_Curve>&            Pcurv,
                         const occ::handle<Adaptor3d_Surface>& S,
                         const double                          Pardeb,
                         const double                          Parfin,
                         const double                          tol3d,
                         double&                               tolreached,
                         const bool                            reverse = false);

void ChFi3d_ComputePCurv(const gp_Pnt2d&            UV1,
                         const gp_Pnt2d&            UV2,
                         occ::handle<Geom2d_Curve>& Pcurv,
                         const double               Pardeb,
                         const double               Parfin,
                         const bool                 reverse = false);

bool ChFi3d_IntTraces(const occ::handle<ChFiDS_SurfData>& fd1,
                      const double                        pref1,
                      double&                             p1,
                      const int                           jf1,
                      const int                           sens1,
                      const occ::handle<ChFiDS_SurfData>& fd2,
                      const double                        pref2,
                      double&                             p2,
                      const int                           jf2,
                      const int                           sens2,
                      const gp_Pnt2d&                     RefP2d,
                      const bool                          Check2dDistance = false,
                      const bool                          enlarge         = false);

//! Set (in the calling thread) while a chamfers' corner is computed on a
//! face beyond their common face: ChFi3d_IsInFront then takes the corner
//! vertex's parameters on that face, which does not hold it, from the
//! nearest point of its surface.
void ChFi3d_SetCornerOnFaceBeyond(const bool theOn);

bool ChFi3d_IsInFront(TopOpeBRepDS_DataStructure&       DStr,
                      const occ::handle<ChFiDS_Stripe>& cd1,
                      const occ::handle<ChFiDS_Stripe>& cd2,
                      const int                         i1,
                      const int                         i2,
                      const int                         sens1,
                      const int                         sens2,
                      double&                           p1,
                      double&                           p2,
                      TopoDS_Face&                      face,
                      bool&                             sameside,
                      int&                              jf1,
                      int&                              jf2,
                      bool&                             visavis,
                      const TopoDS_Vertex&              Vtx,
                      const bool                        Check2dDistance = false,
                      const bool                        enlarge         = false);

void ChFi3d_ProjectPCurv(const occ::handle<Adaptor3d_Curve>&   HCg,
                         const occ::handle<Adaptor3d_Surface>& HSg,
                         occ::handle<Geom2d_Curve>&            Pcurv,
                         const double                          tol3d,
                         double&                               tolreached);

void ChFi3d_ReparamPcurv(const double Uf, const double Ul, occ::handle<Geom2d_Curve>& Pcurv);

void ChFi3d_ComputeArete(const ChFiDS_CommonPoint&        P1,
                         const gp_Pnt2d&                  UV1,
                         const ChFiDS_CommonPoint&        P2,
                         const gp_Pnt2d&                  UV2,
                         const occ::handle<Geom_Surface>& Surf,
                         occ::handle<Geom_Curve>&         C3d,
                         occ::handle<Geom2d_Curve>&       Pcurv,
                         double&                          Pardeb,
                         double&                          Parfin,
                         const double                     tol3d,
                         const double                     tol2d,
                         double&                          tolreached,
                         const int                        IFlag);

occ::handle<TopOpeBRepDS_SurfaceCurveInterference> ChFi3d_FilCurveInDS(
  const int                        Icurv,
  const int                        Isurf,
  const occ::handle<Geom2d_Curve>& Pcurv,
  const TopAbs_Orientation         Et);

TopAbs_Orientation ChFi3d_TrsfTrans(const IntSurf_TypeTrans T1);

Standard_EXPORT void ChFi3d_FilCommonPoint(const BRepBlend_Extremity& SP,
                                           const IntSurf_TypeTrans    TransLine,
                                           const bool                 Start,
                                           ChFiDS_CommonPoint&        CP,
                                           const double               Tol);

int ChFi3d_SolidIndex(const occ::handle<ChFiDS_Spine>& sp,
                      TopOpeBRepDS_DataStructure&      DStr,
                      ChFiDS_Map&                      MapESo,
                      ChFiDS_Map&                      MapESh);

int ChFi3d_IndexPointInDS(const ChFiDS_CommonPoint& P1, TopOpeBRepDS_DataStructure& DStr);

occ::handle<TopOpeBRepDS_CurvePointInterference> ChFi3d_FilPointInDS(const TopAbs_Orientation Et,
                                                                     const int                Ic,
                                                                     const int                Ip,
                                                                     const double             Par,
                                                                     const bool IsVertex = false);

occ::handle<TopOpeBRepDS_CurvePointInterference> ChFi3d_FilVertexInDS(const TopAbs_Orientation Et,
                                                                      const int                Ic,
                                                                      const int                Ip,
                                                                      const double             Par);

void ChFi3d_FilDS(const int                         SolidIndex,
                  const occ::handle<ChFiDS_Stripe>& CorDat,
                  TopOpeBRepDS_DataStructure&       DStr,
                  NCollection_List<ChFiDS_Regul>&   reglist,
                  const double                      tol3d,
                  const double                      tol2d);

void ChFi3d_StripeEdgeInter(const occ::handle<ChFiDS_Stripe>& theStripe1,
                            const occ::handle<ChFiDS_Stripe>& theStripe2,
                            TopOpeBRepDS_DataStructure&       DStr,
                            const double                      tol2d);

int ChFi3d_IndexOfSurfData(const TopoDS_Vertex&              V1,
                           const occ::handle<ChFiDS_Stripe>& CD,
                           int&                              sens);

TopoDS_Edge ChFi3d_EdgeFromV1(const TopoDS_Vertex&              V1,
                              const occ::handle<ChFiDS_Stripe>& CD,
                              int&                              sens);

double ChFi3d_ConvTol2dToTol3d(const occ::handle<Adaptor3d_Surface>& S, const double tol2d);

bool ChFi3d_ComputeCurves(const occ::handle<Adaptor3d_Surface>& S1,
                          const occ::handle<Adaptor3d_Surface>& S2,
                          const NCollection_Array1<double>&     Pardeb,
                          const NCollection_Array1<double>&     Parfin,
                          occ::handle<Geom_Curve>&              C3d,
                          occ::handle<Geom2d_Curve>&            Pc1,
                          occ::handle<Geom2d_Curve>&            Pc2,
                          const double                          tol3d,
                          const double                          tol2d,
                          double&                               tolreached,
                          const bool                            wholeCurv = true);

bool ChFi3d_IntCS(const occ::handle<Adaptor3d_Surface>& S,
                  const occ::handle<Adaptor3d_Curve>&   C,
                  gp_Pnt2d&                             p2dS,
                  double&                               wc);

void ChFi3d_ComputesIntPC(const ChFiDS_FaceInterference&          Fi1,
                          const ChFiDS_FaceInterference&          Fi2,
                          const occ::handle<GeomAdaptor_Surface>& HS1,
                          const occ::handle<GeomAdaptor_Surface>& HS2,
                          double&                                 UInt1,
                          double&                                 UInt2);

void ChFi3d_ComputesIntPC(const ChFiDS_FaceInterference&          Fi1,
                          const ChFiDS_FaceInterference&          Fi2,
                          const occ::handle<GeomAdaptor_Surface>& HS1,
                          const occ::handle<GeomAdaptor_Surface>& HS2,
                          double&                                 UInt1,
                          double&                                 UInt2,
                          gp_Pnt&                                 P);

occ::handle<GeomAdaptor_Surface> ChFi3d_BoundSurf(TopOpeBRepDS_DataStructure&         DStr,
                                                  const occ::handle<ChFiDS_SurfData>& Fd1,
                                                  const int&                          IFaCo1,
                                                  const int&                          IFaArc1);

int ChFi3d_SearchPivot(int* s, double u[3][3], const double t);

bool ChFi3d_SearchFD(TopOpeBRepDS_DataStructure&       DStr,
                     const occ::handle<ChFiDS_Stripe>& cd1,
                     const occ::handle<ChFiDS_Stripe>& cd2,
                     const int                         sens1,
                     const int                         sens2,
                     int&                              i1,
                     int&                              i2,
                     double&                           p1,
                     double&                           p2,
                     const int                         ind1,
                     const int                         ind2,
                     TopoDS_Face&                      face,
                     bool&                             sameside,
                     int&                              jf1,
                     int&                              jf2);

void ChFi3d_Parameters(const occ::handle<Geom_Surface>& S, const gp_Pnt& p3d, double& u, double& v);

void ChFi3d_TrimCurve(const occ::handle<Geom_Curve>&  gc,
                      const gp_Pnt&                   FirstP,
                      const gp_Pnt&                   LastP,
                      occ::handle<Geom_TrimmedCurve>& gtc);

Standard_EXPORT void ChFi3d_PerformElSpine(occ::handle<ChFiDS_ElSpine>& HES,
                                           occ::handle<ChFiDS_Spine>&   Spine,
                                           const GeomAbs_Shape          continuity,
                                           const double                 tol,
                                           const bool                   IsOffset = false,
                                           const int                    StraightPastEnds = 0);

TopoDS_Face ChFi3d_EnlargeFace(const occ::handle<ChFiDS_Spine>&        Spine,
                               const occ::handle<BRepAdaptor_Surface>& HS,
                               const double                            Tol);

void ChFi3d_cherche_face1(const NCollection_List<TopoDS_Shape>& map,
                          const TopoDS_Face&                    F1,
                          TopoDS_Face&                          F);

void ChFi3d_cherche_element(const TopoDS_Vertex& V,
                            const TopoDS_Edge&   E1,
                            const TopoDS_Face&   F1,
                            TopoDS_Edge&         E,
                            TopoDS_Vertex&       Vtx);

double ChFi3d_EvalTolReached(const occ::handle<Adaptor3d_Surface>& S1,
                             const occ::handle<Geom2d_Curve>&      pc1,
                             const occ::handle<Adaptor3d_Surface>& S2,
                             const occ::handle<Geom2d_Curve>&      pc2,
                             const occ::handle<Geom_Curve>&        C);

void ChFi3d_cherche_edge(const TopoDS_Vertex&                    V,
                         const NCollection_Array1<TopoDS_Shape>& E1,
                         const TopoDS_Face&                      F1,
                         TopoDS_Edge&                            E,
                         TopoDS_Vertex&                          Vtx);

int ChFi3d_nbface(const NCollection_List<TopoDS_Shape>& mapVF);

void ChFi3d_edge_common_faces(const NCollection_List<TopoDS_Shape>& mapEF,
                              TopoDS_Face&                          F1,
                              TopoDS_Face&                          F2);

double ChFi3d_AngleEdge(const TopoDS_Vertex& Vtx, const TopoDS_Edge& E1, const TopoDS_Edge& E2);

void ChFi3d_ChercheBordsLibres(const ChFiDS_Map&    myVEMap,
                               const TopoDS_Vertex& V1,
                               bool&                bordlibre,
                               TopoDS_Edge&         edgelibre1,
                               TopoDS_Edge&         edgelibre2);

int ChFi3d_NbNotDegeneratedEdges(const TopoDS_Vertex& Vtx, const ChFiDS_Map& VEMap);
int ChFi3d_NumberOfEdges(const TopoDS_Vertex& Vtx, const ChFiDS_Map& VEMap);

int ChFi3d_NumberOfSharpEdges(const TopoDS_Vertex& Vtx,
                              const ChFiDS_Map&    VEMap,
                              const ChFiDS_Map&    EFmap);

void ChFi3d_cherche_vertex(const TopoDS_Edge& E1,
                           const TopoDS_Edge& E2,
                           TopoDS_Vertex&     vertex,
                           bool&              trouve);

void ChFi3d_Couture(const TopoDS_Face& F, bool& couture, TopoDS_Edge& edgecouture);

void ChFi3d_CoutureOnVertex(const TopoDS_Face&   F,
                            const TopoDS_Vertex& V,
                            bool&                couture,
                            TopoDS_Edge&         edgecouture);

bool ChFi3d_IsPseudoSeam(const TopoDS_Edge& E, const TopoDS_Face& F);

occ::handle<Geom_BSplineCurve> ChFi3d_ApproxByC2(const occ::handle<Geom_Curve>& C);

bool ChFi3d_IsSmooth(const occ::handle<Geom_Curve>& C);

//! Whether the arc of a common point, an edge of face F, bounds besides F
//! a face that has the vertex at the end of the spine (or is an edge of
//! that vertex): the blend meets the face at the end of the spine there.
//! Otherwise the contact line leaves F across the arc before the end.
bool ChFi3d_ArcEndsSpine(const ChFiDS_CommonPoint& CP,
                         const TopoDS_Face&        F,
                         const TopoDS_Vertex&      Bout,
                         const ChFiDS_Map&         EFMap,
                         const ChFiDS_Map&         VFMap);

//! The faces that blends rolling on their edges (obstacles) consume
//! entirely are dropped from the result: their other edges at the ends of
//! those blends are cut there.
//! An end of such a blend on the obstacle edge short of its vertex, where
//! a blend of another stripe of theOthers ends with its contact on the
//! consumed face reduced to that point, counts as an end at that vertex.
void ChFi3d_CutConsumedFaces(TopOpeBRepDS_DataStructure&                         DStr,
                             const occ::handle<ChFiDS_Stripe>&                   CorDat,
                             const ChFiDS_Map&                                   EFMap,
                             const NCollection_List<occ::handle<ChFiDS_Stripe>>* theOthers = nullptr);

//! The faces of the edges of a closed spine that no surface data of the
//! stripe (nor Extra, when given) lies on: the blend's contacts left them
//! all round (an overflow onto the faces beyond), so they lie wholly between
//! the contacts and the blend consumes them. Empty for an open spine.
NCollection_List<TopoDS_Shape> ChFi3d_ConsumedSpineFaces(const TopOpeBRepDS_DataStructure&   DStr,
                                                         const occ::handle<ChFiDS_Stripe>&   CorDat,
                                                         const occ::handle<ChFiDS_SurfData>& Extra,
                                                         const ChFiDS_Map&                   EFMap);

//! A blend between two faces whose contact line on a face runs along a whole
//! edge of that face (a face exactly as wide as the blend's contact distance)
//! is stored as a blend on that edge: its side takes the face beyond the
//! edge, as a blend rolling on an obstacle does, so that the face it
//! consumes is dropped (ChFi3d_CutConsumedFaces) instead of being trimmed to
//! nothing.
void ChFi3d_ContactsAlongFaceEdges(TopOpeBRepDS_DataStructure&       DStr,
                                   const occ::handle<ChFiDS_Stripe>& CorDat,
                                   const ChFiDS_Map&                 EFMap,
                                   const double                      Tol3d);

//! Two ends of analytic blends whose contacts on one face lie on one line
//! and whose other contacts end on edges of two faces of one surface,
//! separated by a notch in its rim: one end's blend runs on over the notch,
//! cut by the notch's faces, up to the other end's section, and the two
//! ends meet there as free ends (one face where their surfaces are one).
void ChFi3d_JoinAcrossNotches(TopOpeBRepDS_DataStructure&                         DStr,
                              const NCollection_List<occ::handle<ChFiDS_Stripe>>& Stripes,
                              const ChFiDS_Map&                                   EFMap,
                              const double                                        tol3d,
                              const double                                        tol2d);

//! Moves the p-curve on its face of FI by whole periods of the face's
//! surface where it lies wholly outside the face's parametric bounds and so
//! comes wholly inside them (a piece of a blend along a closed spine whose
//! contact's parameters run on past the period's end). Returns whether it
//! moved.
bool ChFi3d_PCurveInFacePeriod(ChFiDS_FaceInterference& FI, const TopoDS_Face& F);

//! A contact (CP, at guide parameter W) that left its face F across an
//! edge more than Tol before the spine's end WEnd (its first end if
//! AtFirst), a convex edge whose face beyond does not hold the end vertex
//! Vend: the ball rolls on that edge there (an obstacle, as in the middle
//! of the rounding); no face at the end lies beyond it. With the fillet's
//! spine Sp, only a contact within ten radii of the spine at W.
bool ChFi3d_ObstacleBeforeEnd(const ChFiDS_CommonPoint&        CP,
                              const TopoDS_Face&               F,
                              const TopoDS_Vertex&             Vend,
                              const double                     W,
                              const double                     WEnd,
                              const bool                       AtFirst,
                              const double                     Tol,
                              const ChFiDS_Map&                EFMap,
                              const ChFiDS_Map&                VFMap,
                              const occ::handle<ChFiDS_Spine>& Sp = occ::handle<ChFiDS_Spine>());

//! Edge E of face F holds the spine's end vertex Vend and is convex at its
//! parameter W between F and the face beyond (Fbeyond), which holds Vend
//! too: a face at the end.
bool ChFi3d_ConvexEdgeIntoEndFace(const TopoDS_Edge&   E,
                                  const TopoDS_Face&   F,
                                  const TopoDS_Vertex& Vend,
                                  const double         W,
                                  const ChFiDS_Map&    EFMap,
                                  const ChFiDS_Map&    VFMap,
                                  TopoDS_Face&         Fbeyond);

//! A contact that left its face F more than Tol before the spine's end
//! (parameters W and WEnd, at the first end when AtFirst) across a convex
//! edge into a face at the end (ChFi3d_ConvexEdgeIntoEndFace): the ball may
//! roll on that edge up to that face.
bool ChFi3d_RollsOnEndEdge(const ChFiDS_CommonPoint& CP,
                           const TopoDS_Face&        F,
                           const TopoDS_Vertex&      Vend,
                           const double              W,
                           const double              WEnd,
                           const bool                AtFirst,
                           const double              Tol,
                           const ChFiDS_Map&         EFMap,
                           const ChFiDS_Map&         VFMap);

//! B-spline surface S continued past both ends of one parameter by the
//! screw motion that maps its isolines of that parameter onto each other
//! (a thread's flank, swept along a helix; a surface of revolution), by a
//! turn or its own length in that parameter at most: S's poles and knots
//! over S's range, moved copies of its ends beyond. Null when S is no such
//! sweep (within Tol).
occ::handle<Geom_Surface> ChFi3d_ScrewContinued(const occ::handle<Geom_Surface>& S, const double Tol);

//! Loads into adaptor HS the screw continuation of its surface
//! (ChFi3d_ScrewContinued), its bounds kept, so that a walk past its face's
//! surface follows the sweep instead of the end spans' polynomials.
void ChFi3d_LoadScrewContinued(BRepAdaptor_Surface& HS, const double Tol);

//! The cut of blend surface S by the surface of face C from P1 to P2: the
//! arc of their intersection between those points (its lines that meet end
//! to end), with its p-curves on S (Ps) and on C (Pc), from P1 to P2.
bool ChFi3d_CutBetween(const occ::handle<Geom_Surface>& S,
                       const TopoDS_Face&               C,
                       const gp_Pnt&                    P1,
                       const gp_Pnt&                    P2,
                       const double                     tol3d,
                       occ::handle<Geom_Curve>&         Cc,
                       occ::handle<Geom2d_Curve>&       Ps,
                       occ::handle<Geom2d_Curve>&       Pc,
                       double&                          tolreached);

//! Face F's surface around F, for a walk of radius R past F's boundary: up
//! to its own period's ends about F in a periodic direction, else up to
//! the surface's bounds or F's bounds widened by F's size and ten radii.
TopoDS_Face ChFi3d_WidenedFace(const TopoDS_Face& F, const double R);

//! A contact of the stripe's blend on face F that ends at a vertex V of the
//! edge E between F and the blend's other face Fo (the blend thinner there
//! than V's tolerance: it comes to nothing at V), on another edge of F
//! across which a face Fn goes on tangentially from F, Fn meeting Fo along
//! an edge from V (the spine goes on there): the contact ends on E at V as
//! well (a vertex interference on E with the contact's transition), so that
//! the blend cuts E from F.
void ChFi3d_OwnEdgesAtVertices(const occ::handle<ChFiDS_Stripe>& CorDat,
                               TopOpeBRepDS_DataStructure&       DStr,
                               const ChFiDS_Map&                 VEMap,
                               const ChFiDS_Map&                 EFMap);

//! A rounding that vanishes at its spine's end vertex V, where its faces come
//! tangent, whose walk stopped short of V where the contact on one face F
//! left F across an edge E ending at V into a face Fn that goes on
//! tangentially from F and is tangent to the blend's other face Fo along an
//! edge from V: between Fn and Fo the ball has no width, so the rounding
//! ends there. Whether the end of SD (its start with isFirst) is such, its
//! contacts within Reach of V and within Width of each other.
bool ChFi3d_ContactOntoTangentFaceAtEnd(const occ::handle<ChFiDS_SurfData>& SD,
                                        const bool                          isFirst,
                                        const TopoDS_Vertex&                V,
                                        const TopOpeBRepDS_DataStructure&   DStr,
                                        const ChFiDS_Map&                   EFMap,
                                        const double                        Reach,
                                        const double                        Width);

//! An end made by ChFi3d_Builder::PerformPivotAtStepEnd: the blend's end
//! section (curve Icut on surface Surf) becomes two edges once the stripes
//! are in the data structure, I1 (from point IP to IQ1, at its parameters
//! t1a and t1b, over the strip IFv, which it bounds with orientation OFv)
//! and I2 (the torus's, from IQ1 on); Pc1, Pc2 their curves on Surf, PcFv
//! I1's on the strip.
struct ChFi3d_PivotEnd
{
  int                       Surf = 0, Icut = 0, I1 = 0, I2 = 0, IP = 0, IQ1 = 0, IFv = 0;
  double                    t1a = 0., t1b = 0.;
  occ::handle<Geom2d_Curve> Pc1, Pc2, PcFv;
  TopAbs_Orientation        OFv = TopAbs_FORWARD;
};

//! The ends PerformPivotAtStepEnd made in the computation under way on this
//! thread (cleared as it starts).
NCollection_List<ChFi3d_PivotEnd>& ChFi3d_PivotEnds();

//! The guide HES of a constant-radius rounding's walk between two pieces
//! (its Previous and Next), where the spine turns towards the balls' contacts
//! so sharply that its normal planes turn back past them (an acute concave
//! corner where the spine turns, mitcad#1396), becomes the cubic from the
//! centre of the ball before it to the centre of the ball after it, with the
//! spine's tangents there: the same sections at its ends, normal planes that
//! turn with the ball between them. Other guides are left as they are.
void ChFi3d_UnfoldGuide(const occ::handle<ChFiDS_ElSpine>& HES,
                        const occ::handle<ChFiDS_Spine>&   Spine,
                        const TopOpeBRepDS_DataStructure&  DStr,
                        const double                       Tol);

//! Whether the two faces of the edge meet tangentially all along it with
//! opposite normals, at 0 degrees, the material between them a wedge that
//! thins to nothing (a knife edge): the normals sampled along it all within
//! a thousandth of a radian of opposite (mitcad#1988).
bool ChFi3d_IsKnifeEdge(const TopoDS_Edge& E, const ChFiDS_Map& EFMap);

#endif
