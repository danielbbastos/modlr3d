// Created on: 1993-11-09
// Created by: Laurent BOURESCHE
// Copyright (c) 1993-1999 Matra Datavision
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

#ifndef _ChFi3d_Builder_HeaderFile
#define _ChFi3d_Builder_HeaderFile

#include <BRepAdaptor_Curve2d.hxx>
#include <BRepAdaptor_Surface.hxx>
#include <GeomAbs_Shape.hxx>
#include <ChFiDS_ErrorStatus.hxx>
#include <ChFiDS_Map.hxx>
#include <ChFiDS_Regul.hxx>
#include <NCollection_List.hxx>
#include <ChFiDS_SurfData.hxx>
#include <NCollection_Sequence.hxx>
#include <ChFiDS_StripeMap.hxx>
#include <ChFiDS_ElSpine.hxx>
#include <math_Vector.hxx>
#include <TopoDS_Shape.hxx>
#include <Standard_Integer.hxx>
#include <TopTools_ShapeMapHasher.hxx>
#include <NCollection_DataMap.hxx>
#include <NCollection_Map.hxx>
#include <TopAbs_Orientation.hxx>
#include <TopAbs_State.hxx>
#include <TCollection_AsciiString.hxx>

class TopOpeBRepDS_HDataStructure;
class TopOpeBRepBuild_HBuilder;
class TopoDS_Edge;
class ChFiDS_Spine;
class TopoDS_Vertex;
class Geom_Surface;
class ChFiDS_SurfData;
class Adaptor3d_TopolTool;
class BRepBlend_Line;
class Blend_Point;
class Blend_Function;
class Blend_FuncInv;
class Blend_SurfRstFunction;
class Blend_SurfPointFuncInv;
class Blend_SurfCurvFuncInv;
class Blend_RstRstFunction;
class Blend_CurvPointFuncInv;
class ChFiDS_Stripe;
class BRepTopAdaptor_TopolTool;
class gp_Pnt2d;
class ChFiDS_CommonPoint;
class TopoDS_Face;
class AppBlend_Approx;
class Geom2d_Curve;

//! Root class for calculation of surfaces (fillets,
//! chamfers) destined to smooth edges of
//! a gap on a Shape and the reconstruction of the Shape.
class ChFi3d_Builder
{
public:
  DEFINE_STANDARD_ALLOC

  Standard_EXPORT virtual ~ChFi3d_Builder();

  Standard_EXPORT void SetParams(const double Tang,
                                 const double Tesp,
                                 const double T2d,
                                 const double TApp3d,
                                 const double TolApp2d,
                                 const double Fleche);

  Standard_EXPORT void SetContinuity(const GeomAbs_Shape InternalContinuity,
                                     const double        AngularTolerance);

  //! Makes the contours added afterwards stop at a vertex where their edge
  //! and the next one turn by the angular tolerance (Tang of SetParams) or
  //! more, although the faces on both sides go on tangentially there, unless
  //! the next edge is one of theThrough. By default a contour follows such
  //! edges wherever they turn by less than a right angle. A contour also
  //! goes on into an edge of theThrough whose faces meet at more than the
  //! angular tolerance though within the 0.1 rad that counts as tangent
  //! otherwise (FaceTangency).
  Standard_EXPORT void StopChainsAtTurns(
    const NCollection_Map<TopoDS_Shape, TopTools_ShapeMapHasher>& theThrough);

  //! The vertices where StopChainsAtTurns stopped a contour.
  const NCollection_Map<TopoDS_Shape, TopTools_ShapeMapHasher>& ChainTurnStops() const
  {
    return myTurnStops;
  }

  //! With StopChainsAtTurns: the contours added afterwards also stop at an
  //! end of an edge of theEdges where the next edge is not one of the edges
  //! given to StopChainsAtTurns, although it continues the edge
  //! tangentially (a straight edge running into a rounded corner): the
  //! rounding of exactly those edges ends at that vertex, cut by the face
  //! beyond it, which is tangent to one of the rounding's faces there (as
  //! at a concave crease where a contour stops at a turn).
  Standard_EXPORT void StopChainsAtEndsOf(
    const NCollection_Map<TopoDS_Shape, TopTools_ShapeMapHasher>& theEdges);

  //! The parameters SetParams set (mitcad#1204).
  void Params(double& theTang,
              double& theTesp,
              double& theT2d,
              double& theTApp3d,
              double& theTolApp2d,
              double& theFleche) const
  {
    theTang     = angular;
    theTesp     = tolesp;
    theT2d      = tol2d;
    theTApp3d   = tolapp3d;
    theTolApp2d = tolapp2d;
    theFleche   = fleche;
  }

  //! The shape being filleted (mitcad#1204).
  const TopoDS_Shape& InitialShape() const { return myShape; }

  //! Whether the contours added afterwards also take an edge whose two
  //! faces meet tangentially (a chamfer across the edge of a rounding and
  //! the face it runs into: the bevel joins a point on either face at its
  //! distance from the edge, mitcad#3038). Off by default: such an edge
  //! has no rounding, and a chamfer took none either.
  void SetTangentEdges(const bool theOn) { myTangentEdges = theOn; }

  //! Whether SetTangentEdges is on.
  bool TangentEdges() const { return myTangentEdges; }

  //! Whether StopChainsAtTurns was called, and its edges (mitcad#1204).
  bool StopsChainsAtTurns() const { return myStopAtTurns; }

  const NCollection_Map<TopoDS_Shape, TopTools_ShapeMapHasher>& ChainTurnThrough() const
  {
    return myTurnThrough;
  }

  //! extracts from the list the contour containing edge E.
  Standard_EXPORT void Remove(const TopoDS_Edge& E);

  //! gives the number of the contour containing E or 0
  //! if E does not belong to any contour.
  Standard_EXPORT int Contains(const TopoDS_Edge& E) const;

  //! gives the number of the contour containing E or 0
  //! if E does not belong to any contour.
  //! Sets in IndexInSpine the index of E in the contour if it's found
  Standard_EXPORT int Contains(const TopoDS_Edge& E, int& IndexInSpine) const;

  //! gives the number of disjoint contours on which
  //! the fillets are calculated
  Standard_EXPORT int NbElements() const;

  //! gives the n'th set of edges (contour)
  //! if I >NbElements()
  Standard_EXPORT occ::handle<ChFiDS_Spine> Value(const int I) const;

  //! returns the length of the contour of index IC.
  Standard_EXPORT double Length(const int IC) const;

  //! returns the First vertex V of
  //! the contour of index IC.
  Standard_EXPORT TopoDS_Vertex FirstVertex(const int IC) const;

  //! returns the Last vertex V of
  //! the contour of index IC.
  Standard_EXPORT TopoDS_Vertex LastVertex(const int IC) const;

  //! returns the abscissa of the vertex V on
  //! the contour of index IC.
  Standard_EXPORT double Abscissa(const int IC, const TopoDS_Vertex& V) const;

  //! returns the relative abscissa([0.,1.]) of the
  //! vertex V on the contour of index IC.
  Standard_EXPORT double RelativeAbscissa(const int IC, const TopoDS_Vertex& V) const;

  //! returns true if the contour of index IC is closed
  //! an tangent.
  Standard_EXPORT bool ClosedAndTangent(const int IC) const;

  //! returns true if the contour of index IC is closed
  Standard_EXPORT bool Closed(const int IC) const;

  //! general calculation of geometry on all edges,
  //! topologic reconstruction.
  Standard_EXPORT void Compute();

  //! returns True if the computation is success
  Standard_EXPORT bool IsDone() const;

  //! if (Isdone()) makes the result.
  //! if (!Isdone())
  Standard_EXPORT TopoDS_Shape Shape() const;

  //! Advanced function for the history
  Standard_EXPORT const NCollection_List<TopoDS_Shape>& Generated(const TopoDS_Shape& EouV);

  //! Returns the number of contours on which the calculation
  //! has failed.
  Standard_EXPORT int NbFaultyContours() const;

  //! Returns the number of I'th contour on which the calculation
  //! has failed.
  Standard_EXPORT int FaultyContour(const int I) const;

  //! Returns the number of surfaces calculated on the contour IC.
  Standard_EXPORT int NbComputedSurfaces(const int IC) const;

  //! Returns the IS'th surface calculated on the contour IC.
  Standard_EXPORT occ::handle<Geom_Surface> ComputedSurface(const int IC, const int IS) const;

  //! Returns the number of vertices on which the calculation
  //! has failed.
  Standard_EXPORT int NbFaultyVertices() const;

  //! Returns the IV'th vertex on which the calculation has failed.
  Standard_EXPORT TopoDS_Vertex FaultyVertex(const int IV) const;

  //! returns True if a partial result has been calculated
  Standard_EXPORT bool HasResult() const;

  //! if (HasResult()) returns partial result
  //! if (!HasResult())
  Standard_EXPORT TopoDS_Shape BadShape() const;

  //! for the stripe IC ,indication on the cause
  //! of failure WalkingFailure,TwistedSurface,Error, Ok
  Standard_EXPORT ChFiDS_ErrorStatus StripeStatus(const int IC) const;

  //! Where the last computation stopped, when it is not done.
  enum FailureKind
  {
    Failure_None,         //!< done, or not computed
    Failure_NoStart,      //!< no start section for a contour's blend
    Failure_Walk,         //!< the walk of a contour's blend between two faces stops
    Failure_WalkOnEdge,   //!< the walk of a contour's blend rolling on an edge stops
    Failure_Twisted,      //!< a contour's blend surface twists
    Failure_Stripe,       //!< a contour's blend fails otherwise (an exception)
    Failure_Overlap,      //!< blends overlapping on a face between their edges, computed
                          //!< again across that face, fail
    Failure_Crossing,     //!< blends whose contacts cross on a face, computed again
                          //!< to be cut by each other, fail
    Failure_Intersecting, //!< the blends of two contours intersect each other
    Failure_Corner,       //!< a corner at a vertex (FaultyVertex)
    Failure_PartialCorner, //!< a corner built in part only (HasResult)
    Failure_NoResult       //!< blends computed, but put into no solid of the body
  };

  //! Where the last computation stopped (Failure_None when it is done).
  FailureKind Failure() const { return myFailure; }

  //! The contour the last computation stopped at (its index IC), 0 for
  //! none or a corner.
  Standard_EXPORT int FailedContour() const;

  //! The corner the computation builds at a vertex where blends end or
  //! meet: one blend's end (PerformOneCorner), one blend's mitred end
  //! (PerformMitredEnd), one blend's end over several surfdatas
  //! (PerformMoreSurfdata), one blend's end where more than three sharp
  //! edges meet (PerformIntersectionAtEnd), two blends meeting
  //! (PerformTwoCorner), three blends (PerformThreeCorner), more blends or
  //! more sharp edges (PerformMoreThreeCorner), blends ending in points
  //! (PerformSingularCorner).
  enum CornerKind
  {
    Corner_None,
    Corner_End,
    Corner_EndMitred,
    Corner_EndMoreSurfdata,
    Corner_EndAtIntersection,
    Corner_Two,
    Corner_Three,
    Corner_More,
    Corner_Singular
  };

  //! The corner the last computation failed to build at faulty vertex IV
  //! (as FaultyVertex(IV); Corner_None out of range).
  Standard_EXPORT CornerKind FailedCorner(const int IV) const;

  //! The number of blends that end or meet at faulty vertex IV.
  Standard_EXPORT int FailedCornerBlends(const int IV) const;

  //! The number of sharp edges at faulty vertex IV.
  Standard_EXPORT int FailedCornerEdges(const int IV) const;

  //! The message of the exception the corner at faulty vertex IV failed
  //! with (empty when it was not done without one).
  Standard_EXPORT TCollection_AsciiString FailedCornerMessage(const int IV) const;

  //! Reset all results of compute and returns the algorithm
  //! in the state of the last acquisition to enable modification of contours or areas.
  Standard_EXPORT void Reset();

  //! Returns the Builder of topologic operations.
  Standard_EXPORT occ::handle<TopOpeBRepBuild_HBuilder> Builder() const;

  //! Method, implemented in the inheritants, calculates
  //! the elements of construction of the surface (fillet or
  //! chamfer).
  Standard_EXPORT bool SplitKPart(const occ::handle<ChFiDS_SurfData>&                 Data,
                                  NCollection_Sequence<occ::handle<ChFiDS_SurfData>>& SetData,
                                  const occ::handle<ChFiDS_Spine>&                    Spine,
                                  const int                                           Iedge,
                                  const occ::handle<Adaptor3d_Surface>&               S1,
                                  const occ::handle<Adaptor3d_TopolTool>&             I1,
                                  const occ::handle<Adaptor3d_Surface>&               S2,
                                  const occ::handle<Adaptor3d_TopolTool>&             I2,
                                  bool&                                               Intf,
                                  bool&                                               Intl);

  Standard_EXPORT bool PerformTwoCornerbyInter(const int Index);

  //! The corner of two stripes at vertex Index where one of them is a
  //! stripe of a tangent ride (RideOnBlend) whose side on the face between
  //! the two roundings ends at a mere point on the face at the end, the
  //! other's other side on that face: the other is cut by the ride
  //! stripe's blend, the ride stripe by the other's blend and by the face at
  //! the end. Returns false (nothing changed) where the corner is not so.
  Standard_EXPORT bool PerformTwoCornerAtRideEnd(const int Index);

  //! The corner of two stripes at vertex Index where one (the rider)
  //! meets, on the face between them, no piece of the other but the corner
  //! of three blends at the other's other end, whose patch continues the
  //! other along that face: the rider is cut where its contact crosses the
  //! patch's, and rolls on from there between its other face and the patch,
  //! then the other's blend, cut by the face at the end (patch 1727).
  //! Returns false (nothing changed) where the corner is not so.
  Standard_EXPORT bool PerformRideOnCornerAtEnd(const int Index);

  //! Of two stripes ending at vertex Index, the face between them narrowing
  //! to nothing before it: the rider cut where its contact on that face
  //! crosses the other stripe's, walked on over the other stripe's blend
  //! to the face at the end, which cuts both (patch 1728). Returns false
  //! (nothing changed) where the corner is not so.
  Standard_EXPORT bool PerformRideOnStripeAtEnd(const int Index);

  //! The blend of stripe B walked between face Other and Support (on its
  //! side OnSupport) along Guide from parameter W towards WEnd, starting at
  //! the ball touching them at POnSupport and POnOther; stopped where it
  //! leaves Support where StopOnSupport. Last: the parameter reached.
  //! With End, the walked line ends in that section past WEnd (an end the
  //! walk cannot reach, rideFoldEnd, patch 1728).
  Standard_EXPORT bool RideOnCornerWalk(occ::handle<ChFiDS_SurfData>&      Data,
                                        const occ::handle<ChFiDS_Stripe>&  B,
                                        const occ::handle<ChFiDS_ElSpine>& Guide,
                                        const TopoDS_Face&                 Support,
                                        const TopoDS_Face&                 Other,
                                        const int                          OnSupport,
                                        const double                       W,
                                        const double                       WEnd,
                                        const gp_Pnt&                      POnSupport,
                                        const gp_Pnt&                      POnOther,
                                        bool                               StopOnSupport,
                                        double&                            Last,
                                        const Blend_Point*                 End = nullptr);

protected:
  //! Whether a ball of spine Sp rolling on the edges of face F before the
  //! faces beyond (RollsBeforeTangent) passes over its edge E as over a
  //! vertex: E shorter than the ball's reach on it can tell, a sliver edge
  //! between such faces.
  Standard_EXPORT bool PassesOverEdge(const occ::handle<ChFiDS_Spine>& Sp,
                                      const TopoDS_Face&               F,
                                      const TopoDS_Edge&               E) const;

  Standard_EXPORT ChFi3d_Builder(const TopoDS_Shape& S, const double Ta);

  Standard_EXPORT virtual void SimulKPart(const occ::handle<ChFiDS_SurfData>& SD) const = 0;

  Standard_EXPORT virtual bool SimulSurf(occ::handle<ChFiDS_SurfData>&           Data,
                                         const occ::handle<ChFiDS_ElSpine>&      Guide,
                                         const occ::handle<ChFiDS_Spine>&        Spine,
                                         const int                               Choix,
                                         const occ::handle<BRepAdaptor_Surface>& S1,
                                         const occ::handle<Adaptor3d_TopolTool>& I1,
                                         const occ::handle<BRepAdaptor_Surface>& S2,
                                         const occ::handle<Adaptor3d_TopolTool>& I2,
                                         const double                            TolGuide,
                                         double&                                 First,
                                         double&                                 Last,
                                         const bool                              Inside,
                                         const bool                              Appro,
                                         const bool                              Forward,
                                         const bool                              RecOnS1,
                                         const bool                              RecOnS2,
                                         const math_Vector&                      Soldep,
                                         int&                                    Intf,
                                         int&                                    Intl) = 0;

  Standard_EXPORT virtual void SimulSurf(occ::handle<ChFiDS_SurfData>&           Data,
                                         const occ::handle<ChFiDS_ElSpine>&      Guide,
                                         const occ::handle<ChFiDS_Spine>&        Spine,
                                         const int                               Choix,
                                         const occ::handle<BRepAdaptor_Surface>& S1,
                                         const occ::handle<Adaptor3d_TopolTool>& I1,
                                         const occ::handle<BRepAdaptor_Curve2d>& PC1,
                                         const occ::handle<BRepAdaptor_Surface>& Sref1,
                                         const occ::handle<BRepAdaptor_Curve2d>& PCref1,
                                         bool&                                   Decroch1,
                                         const occ::handle<BRepAdaptor_Surface>& S2,
                                         const occ::handle<Adaptor3d_TopolTool>& I2,
                                         const TopAbs_Orientation                Or2,
                                         const double                            Fleche,
                                         const double                            TolGuide,
                                         double&                                 First,
                                         double&                                 Last,
                                         const bool                              Inside,
                                         const bool                              Appro,
                                         const bool                              Forward,
                                         const bool                              RecP,
                                         const bool                              RecS,
                                         const bool                              RecRst,
                                         const math_Vector&                      Soldep);

  Standard_EXPORT virtual void SimulSurf(occ::handle<ChFiDS_SurfData>&           Data,
                                         const occ::handle<ChFiDS_ElSpine>&      Guide,
                                         const occ::handle<ChFiDS_Spine>&        Spine,
                                         const int                               Choix,
                                         const occ::handle<BRepAdaptor_Surface>& S1,
                                         const occ::handle<Adaptor3d_TopolTool>& I1,
                                         const TopAbs_Orientation                Or1,
                                         const occ::handle<BRepAdaptor_Surface>& S2,
                                         const occ::handle<Adaptor3d_TopolTool>& I2,
                                         const occ::handle<BRepAdaptor_Curve2d>& PC2,
                                         const occ::handle<BRepAdaptor_Surface>& Sref2,
                                         const occ::handle<BRepAdaptor_Curve2d>& PCref2,
                                         bool&                                   Decroch2,
                                         const double                            Fleche,
                                         const double                            TolGuide,
                                         double&                                 First,
                                         double&                                 Last,
                                         const bool                              Inside,
                                         const bool                              Appro,
                                         const bool                              Forward,
                                         const bool                              RecP,
                                         const bool                              RecS,
                                         const bool                              RecRst,
                                         const math_Vector&                      Soldep);

  Standard_EXPORT virtual void SimulSurf(occ::handle<ChFiDS_SurfData>&           Data,
                                         const occ::handle<ChFiDS_ElSpine>&      Guide,
                                         const occ::handle<ChFiDS_Spine>&        Spine,
                                         const int                               Choix,
                                         const occ::handle<BRepAdaptor_Surface>& S1,
                                         const occ::handle<Adaptor3d_TopolTool>& I1,
                                         const occ::handle<BRepAdaptor_Curve2d>& PC1,
                                         const occ::handle<BRepAdaptor_Surface>& Sref1,
                                         const occ::handle<BRepAdaptor_Curve2d>& PCref1,
                                         bool&                                   Decroch1,
                                         const TopAbs_Orientation                Or1,
                                         const occ::handle<BRepAdaptor_Surface>& S2,
                                         const occ::handle<Adaptor3d_TopolTool>& I2,
                                         const occ::handle<BRepAdaptor_Curve2d>& PC2,
                                         const occ::handle<BRepAdaptor_Surface>& Sref2,
                                         const occ::handle<BRepAdaptor_Curve2d>& PCref2,
                                         bool&                                   Decroch2,
                                         const TopAbs_Orientation                Or2,
                                         const double                            Fleche,
                                         const double                            TolGuide,
                                         double&                                 First,
                                         double&                                 Last,
                                         const bool                              Inside,
                                         const bool                              Appro,
                                         const bool                              Forward,
                                         const bool                              RecP1,
                                         const bool                              RecRst1,
                                         const bool                              RecP2,
                                         const bool                              RecRst2,
                                         const math_Vector&                      Soldep);

  Standard_EXPORT bool SimulData(occ::handle<ChFiDS_SurfData>&           Data,
                                 const occ::handle<ChFiDS_ElSpine>&      Guide,
                                 const occ::handle<ChFiDS_ElSpine>&      AdditionalGuide,
                                 occ::handle<BRepBlend_Line>&            Lin,
                                 const occ::handle<Adaptor3d_Surface>&   S1,
                                 const occ::handle<Adaptor3d_TopolTool>& I1,
                                 const occ::handle<Adaptor3d_Surface>&   S2,
                                 const occ::handle<Adaptor3d_TopolTool>& I2,
                                 Blend_Function&                         Func,
                                 Blend_FuncInv&                          FInv,
                                 const double                            PFirst,
                                 const double                            MaxStep,
                                 const double                            Fleche,
                                 const double                            TolGuide,
                                 double&                                 First,
                                 double&                                 Last,
                                 const bool                              Inside,
                                 const bool                              Appro,
                                 const bool                              Forward,
                                 const math_Vector&                      Soldep,
                                 const int                               NbSecMin,
                                 const bool                              RecOnS1 = false,
                                 const bool                              RecOnS2 = false);

  Standard_EXPORT bool SimulData(occ::handle<ChFiDS_SurfData>&           Data,
                                 const occ::handle<ChFiDS_ElSpine>&      HGuide,
                                 occ::handle<BRepBlend_Line>&            Lin,
                                 const occ::handle<Adaptor3d_Surface>&   S1,
                                 const occ::handle<Adaptor3d_TopolTool>& I1,
                                 const occ::handle<Adaptor3d_Surface>&   S2,
                                 const occ::handle<Adaptor2d_Curve2d>&   PC2,
                                 const occ::handle<Adaptor3d_TopolTool>& I2,
                                 bool&                                   Decroch,
                                 Blend_SurfRstFunction&                  Func,
                                 Blend_FuncInv&                          FInv,
                                 Blend_SurfPointFuncInv&                 FInvP,
                                 Blend_SurfCurvFuncInv&                  FInvC,
                                 const double                            PFirst,
                                 const double                            MaxStep,
                                 const double                            Fleche,
                                 const double                            TolGuide,
                                 double&                                 First,
                                 double&                                 Last,
                                 const math_Vector&                      Soldep,
                                 const int                               NbSecMin,
                                 const bool                              Inside,
                                 const bool                              Appro,
                                 const bool                              Forward,
                                 const bool                              RecP,
                                 const bool                              RecS,
                                 const bool                              RecRst);

  Standard_EXPORT bool SimulData(occ::handle<ChFiDS_SurfData>&           Data,
                                 const occ::handle<ChFiDS_ElSpine>&      HGuide,
                                 occ::handle<BRepBlend_Line>&            Lin,
                                 const occ::handle<Adaptor3d_Surface>&   S1,
                                 const occ::handle<Adaptor2d_Curve2d>&   PC1,
                                 const occ::handle<Adaptor3d_TopolTool>& I1,
                                 bool&                                   Decroch1,
                                 const occ::handle<Adaptor3d_Surface>&   S2,
                                 const occ::handle<Adaptor2d_Curve2d>&   PC2,
                                 const occ::handle<Adaptor3d_TopolTool>& I2,
                                 bool&                                   Decroch2,
                                 Blend_RstRstFunction&                   Func,
                                 Blend_SurfCurvFuncInv&                  FInv1,
                                 Blend_CurvPointFuncInv&                 FInvP1,
                                 Blend_SurfCurvFuncInv&                  FInv2,
                                 Blend_CurvPointFuncInv&                 FInvP2,
                                 const double                            PFirst,
                                 const double                            MaxStep,
                                 const double                            Fleche,
                                 const double                            TolGuide,
                                 double&                                 First,
                                 double&                                 Last,
                                 const math_Vector&                      Soldep,
                                 const int                               NbSecMin,
                                 const bool                              Inside,
                                 const bool                              Appro,
                                 const bool                              Forward,
                                 const bool                              RecP1,
                                 const bool                              RecRst1,
                                 const bool                              RecP2,
                                 const bool                              RecRst2);

  Standard_EXPORT virtual void SetRegul() = 0;

  Standard_EXPORT bool PerformElement(const occ::handle<ChFiDS_Spine>& CElement,
                                      const double                     Offset,
                                      const TopoDS_Face&               theFirstFace);

  Standard_EXPORT void PerformExtremity(const occ::handle<ChFiDS_Spine>& CElement);

  Standard_EXPORT void PerformSetOfSurf(occ::handle<ChFiDS_Stripe>& S, const bool Simul = false);

  Standard_EXPORT void PerformSetOfKPart(occ::handle<ChFiDS_Stripe>& S, const bool Simul = false);

  Standard_EXPORT void PerformSetOfKGen(occ::handle<ChFiDS_Stripe>& S, const bool Simul = false);

  Standard_EXPORT void Trunc(const occ::handle<ChFiDS_SurfData>&   SD,
                             const occ::handle<ChFiDS_Spine>&      Spine,
                             const occ::handle<Adaptor3d_Surface>& S1,
                             const occ::handle<Adaptor3d_Surface>& S2,
                             const int                             iedge,
                             const bool                            isfirst,
                             const int                             cntlFiOnS);

  Standard_EXPORT void CallPerformSurf(occ::handle<ChFiDS_Stripe>&                         Stripe,
                                       const bool                                          Simul,
                                       NCollection_Sequence<occ::handle<ChFiDS_SurfData>>& SeqSD,
                                       occ::handle<ChFiDS_SurfData>&                       SD,
                                       const occ::handle<ChFiDS_ElSpine>&                  Guide,
                                       const occ::handle<ChFiDS_Spine>&                    Spine,
                                       const occ::handle<BRepAdaptor_Surface>&             HS1,
                                       const occ::handle<BRepAdaptor_Surface>&             HS3,
                                       const gp_Pnt2d&                                     P1,
                                       const gp_Pnt2d&                                     P3,
                                       const occ::handle<Adaptor3d_TopolTool>&             I1,
                                       const occ::handle<BRepAdaptor_Surface>&             HS2,
                                       const occ::handle<BRepAdaptor_Surface>&             HS4,
                                       const gp_Pnt2d&                                     P2,
                                       const gp_Pnt2d&                                     P4,
                                       const occ::handle<Adaptor3d_TopolTool>&             I2,
                                       const double                                        MaxStep,
                                       const double                                        Fleche,
                                       const double                                        TolGuide,
                                       double&                                             First,
                                       double&                                             Last,
                                       const bool                                          Inside,
                                       const bool                                          Appro,
                                       const bool                                          Forward,
                                       const bool                                          RecOnS1,
                                       const bool                                          RecOnS2,
                                       math_Vector&                                        Soldep,
                                       int&                                                Intf,
                                       int&                                                Intl,
                                       occ::handle<BRepAdaptor_Surface>&                   Surf1,
                                       occ::handle<BRepAdaptor_Surface>&                   Surf2);

  //! Method, implemented in the inheritants, calculating
  //! elements of construction of the surface (fillet or
  //! chamfer).
  Standard_EXPORT virtual bool PerformSurf(NCollection_Sequence<occ::handle<ChFiDS_SurfData>>& Data,
                                           const occ::handle<ChFiDS_ElSpine>&      Guide,
                                           const occ::handle<ChFiDS_Spine>&        Spine,
                                           const int                               Choix,
                                           const occ::handle<BRepAdaptor_Surface>& S1,
                                           const occ::handle<Adaptor3d_TopolTool>& I1,
                                           const occ::handle<BRepAdaptor_Surface>& S2,
                                           const occ::handle<Adaptor3d_TopolTool>& I2,
                                           const double                            MaxStep,
                                           const double                            Fleche,
                                           const double                            TolGuide,
                                           double&                                 First,
                                           double&                                 Last,
                                           const bool                              Inside,
                                           const bool                              Appro,
                                           const bool                              Forward,
                                           const bool                              RecOnS1,
                                           const bool                              RecOnS2,
                                           const math_Vector&                      Soldep,
                                           int&                                    Intf,
                                           int&                                    Intl) = 0;

  //! Method, implemented in inheritants, calculates
  //! the elements of construction of the surface (fillet
  //! or chamfer) contact edge/face.
  Standard_EXPORT virtual void PerformSurf(NCollection_Sequence<occ::handle<ChFiDS_SurfData>>& Data,
                                           const occ::handle<ChFiDS_ElSpine>&      Guide,
                                           const occ::handle<ChFiDS_Spine>&        Spine,
                                           const int                               Choix,
                                           const occ::handle<BRepAdaptor_Surface>& S1,
                                           const occ::handle<Adaptor3d_TopolTool>& I1,
                                           const occ::handle<BRepAdaptor_Curve2d>& PC1,
                                           const occ::handle<BRepAdaptor_Surface>& Sref1,
                                           const occ::handle<BRepAdaptor_Curve2d>& PCref1,
                                           bool&                                   Decroch1,
                                           const occ::handle<BRepAdaptor_Surface>& S2,
                                           const occ::handle<Adaptor3d_TopolTool>& I2,
                                           const TopAbs_Orientation                Or2,
                                           const double                            MaxStep,
                                           const double                            Fleche,
                                           const double                            TolGuide,
                                           double&                                 First,
                                           double&                                 Last,
                                           const bool                              Inside,
                                           const bool                              Appro,
                                           const bool                              Forward,
                                           const bool                              RecP,
                                           const bool                              RecS,
                                           const bool                              RecRst,
                                           const math_Vector&                      Soldep);

  //! Method, implemented in inheritants, calculates
  //! the elements of construction of the surface (fillet
  //! or chamfer) contact edge/face.
  Standard_EXPORT virtual void PerformSurf(NCollection_Sequence<occ::handle<ChFiDS_SurfData>>& Data,
                                           const occ::handle<ChFiDS_ElSpine>&      Guide,
                                           const occ::handle<ChFiDS_Spine>&        Spine,
                                           const int                               Choix,
                                           const occ::handle<BRepAdaptor_Surface>& S1,
                                           const occ::handle<Adaptor3d_TopolTool>& I1,
                                           const TopAbs_Orientation                Or1,
                                           const occ::handle<BRepAdaptor_Surface>& S2,
                                           const occ::handle<Adaptor3d_TopolTool>& I2,
                                           const occ::handle<BRepAdaptor_Curve2d>& PC2,
                                           const occ::handle<BRepAdaptor_Surface>& Sref2,
                                           const occ::handle<BRepAdaptor_Curve2d>& PCref2,
                                           bool&                                   Decroch2,
                                           const double                            MaxStep,
                                           const double                            Fleche,
                                           const double                            TolGuide,
                                           double&                                 First,
                                           double&                                 Last,
                                           const bool                              Inside,
                                           const bool                              Appro,
                                           const bool                              Forward,
                                           const bool                              RecP,
                                           const bool                              RecS,
                                           const bool                              RecRst,
                                           const math_Vector&                      Soldep);

  //! Method, implemented in inheritants, calculates
  //! the elements of construction of the surface (fillet
  //! or chamfer) contact edge/edge.
  Standard_EXPORT virtual void PerformSurf(NCollection_Sequence<occ::handle<ChFiDS_SurfData>>& Data,
                                           const occ::handle<ChFiDS_ElSpine>&      Guide,
                                           const occ::handle<ChFiDS_Spine>&        Spine,
                                           const int                               Choix,
                                           const occ::handle<BRepAdaptor_Surface>& S1,
                                           const occ::handle<Adaptor3d_TopolTool>& I1,
                                           const occ::handle<BRepAdaptor_Curve2d>& PC1,
                                           const occ::handle<BRepAdaptor_Surface>& Sref1,
                                           const occ::handle<BRepAdaptor_Curve2d>& PCref1,
                                           bool&                                   Decroch1,
                                           const TopAbs_Orientation                Or1,
                                           const occ::handle<BRepAdaptor_Surface>& S2,
                                           const occ::handle<Adaptor3d_TopolTool>& I2,
                                           const occ::handle<BRepAdaptor_Curve2d>& PC2,
                                           const occ::handle<BRepAdaptor_Surface>& Sref2,
                                           const occ::handle<BRepAdaptor_Curve2d>& PCref2,
                                           bool&                                   Decroch2,
                                           const TopAbs_Orientation                Or2,
                                           const double                            MaxStep,
                                           const double                            Fleche,
                                           const double                            TolGuide,
                                           double&                                 First,
                                           double&                                 Last,
                                           const bool                              Inside,
                                           const bool                              Appro,
                                           const bool                              Forward,
                                           const bool                              RecP1,
                                           const bool                              RecRst1,
                                           const bool                              RecP2,
                                           const bool                              RecRst2,
                                           const math_Vector&                      Soldep);

  Standard_EXPORT virtual void PerformTwoCorner(const int Index) = 0;

  Standard_EXPORT virtual void PerformThreeCorner(const int Index) = 0;

  Standard_EXPORT void PerformMoreThreeCorner(const int Index, const int nbcourb);

  Standard_EXPORT virtual void ExtentOneCorner(const TopoDS_Vertex&              V,
                                               const occ::handle<ChFiDS_Stripe>& S) = 0;

  Standard_EXPORT virtual void ExtentTwoCorner(
    const TopoDS_Vertex&                                V,
    const NCollection_List<occ::handle<ChFiDS_Stripe>>& LS) = 0;

  Standard_EXPORT virtual void ExtentThreeCorner(
    const TopoDS_Vertex&                                V,
    const NCollection_List<occ::handle<ChFiDS_Stripe>>& LS) = 0;

  Standard_EXPORT virtual bool PerformFirstSection(const occ::handle<ChFiDS_Spine>&        S,
                                                   const occ::handle<ChFiDS_ElSpine>&      HGuide,
                                                   const int                               Choix,
                                                   occ::handle<BRepAdaptor_Surface>&       S1,
                                                   occ::handle<BRepAdaptor_Surface>&       S2,
                                                   const occ::handle<Adaptor3d_TopolTool>& I1,
                                                   const occ::handle<Adaptor3d_TopolTool>& I2,
                                                   const double                            Par,
                                                   math_Vector&                            SolDep,
                                                   TopAbs_State&                           Pos1,
                                                   TopAbs_State& Pos2) const = 0;

  Standard_EXPORT bool SearchFace(const occ::handle<ChFiDS_Spine>& Sp,
                                  const ChFiDS_CommonPoint&        Pc,
                                  const TopoDS_Face&               FRef,
                                  TopoDS_Face&                     FVoi) const;

  Standard_EXPORT bool StripeOrientations(const occ::handle<ChFiDS_Spine>& Sp,
                                          TopAbs_Orientation&              Or1,
                                          TopAbs_Orientation&              Or2,
                                          int&                             ChoixConge) const;

  //! Calculates a Line of contact face/face.
  Standard_EXPORT bool ComputeData(occ::handle<ChFiDS_SurfData>&           Data,
                                   const occ::handle<ChFiDS_ElSpine>&      Guide,
                                   const occ::handle<ChFiDS_Spine>&        Spine,
                                   occ::handle<BRepBlend_Line>&            Lin,
                                   const occ::handle<Adaptor3d_Surface>&   S1,
                                   const occ::handle<Adaptor3d_TopolTool>& I1,
                                   const occ::handle<Adaptor3d_Surface>&   S2,
                                   const occ::handle<Adaptor3d_TopolTool>& I2,
                                   Blend_Function&                         Func,
                                   Blend_FuncInv&                          FInv,
                                   const double                            PFirst,
                                   const double                            MaxStep,
                                   const double                            Fleche,
                                   const double                            TolGuide,
                                   double&                                 First,
                                   double&                                 Last,
                                   const bool                              Inside,
                                   const bool                              Appro,
                                   const bool                              Forward,
                                   const math_Vector&                      Soldep,
                                   int&                                    Intf,
                                   int&                                    Intl,
                                   bool&                                   Gd1,
                                   bool&                                   Gd2,
                                   bool&                                   Gf1,
                                   bool&                                   Gf2,
                                   const bool                              RecOnS1 = false,
                                   const bool                              RecOnS2 = false);

  //! Calculates a Line of contact edge/face.
  Standard_EXPORT bool ComputeData(occ::handle<ChFiDS_SurfData>&           Data,
                                   const occ::handle<ChFiDS_ElSpine>&      HGuide,
                                   occ::handle<BRepBlend_Line>&            Lin,
                                   const occ::handle<Adaptor3d_Surface>&   S1,
                                   const occ::handle<Adaptor3d_TopolTool>& I1,
                                   const occ::handle<Adaptor3d_Surface>&   S2,
                                   const occ::handle<Adaptor2d_Curve2d>&   PC2,
                                   const occ::handle<Adaptor3d_TopolTool>& I2,
                                   bool&                                   Decroch,
                                   Blend_SurfRstFunction&                  Func,
                                   Blend_FuncInv&                          FInv,
                                   Blend_SurfPointFuncInv&                 FInvP,
                                   Blend_SurfCurvFuncInv&                  FInvC,
                                   const double                            PFirst,
                                   const double                            MaxStep,
                                   const double                            Fleche,
                                   const double                            TolGuide,
                                   double&                                 First,
                                   double&                                 Last,
                                   const math_Vector&                      Soldep,
                                   const bool                              Inside,
                                   const bool                              Appro,
                                   const bool                              Forward,
                                   const bool                              RecP,
                                   const bool                              RecS,
                                   const bool                              RecRst);

  //! Calculates a Line of contact edge/edge.
  Standard_EXPORT bool ComputeData(occ::handle<ChFiDS_SurfData>&           Data,
                                   const occ::handle<ChFiDS_ElSpine>&      HGuide,
                                   occ::handle<BRepBlend_Line>&            Lin,
                                   const occ::handle<Adaptor3d_Surface>&   S1,
                                   const occ::handle<Adaptor2d_Curve2d>&   PC1,
                                   const occ::handle<Adaptor3d_TopolTool>& I1,
                                   bool&                                   Decroch1,
                                   const occ::handle<Adaptor3d_Surface>&   S2,
                                   const occ::handle<Adaptor2d_Curve2d>&   PC2,
                                   const occ::handle<Adaptor3d_TopolTool>& I2,
                                   bool&                                   Decroch2,
                                   Blend_RstRstFunction&                   Func,
                                   Blend_SurfCurvFuncInv&                  FInv1,
                                   Blend_CurvPointFuncInv&                 FInvP1,
                                   Blend_SurfCurvFuncInv&                  FInv2,
                                   Blend_CurvPointFuncInv&                 FInvP2,
                                   const double                            PFirst,
                                   const double                            MaxStep,
                                   const double                            Fleche,
                                   const double                            TolGuide,
                                   double&                                 First,
                                   double&                                 Last,
                                   const math_Vector&                      Soldep,
                                   const bool                              Inside,
                                   const bool                              Appro,
                                   const bool                              Forward,
                                   const bool                              RecP1,
                                   const bool                              RecRst1,
                                   const bool                              RecP2,
                                   const bool                              RecRst2);

  Standard_EXPORT bool CompleteData(occ::handle<ChFiDS_SurfData>&         Data,
                                    Blend_Function&                       Func,
                                    occ::handle<BRepBlend_Line>&          Lin,
                                    const occ::handle<Adaptor3d_Surface>& S1,
                                    const occ::handle<Adaptor3d_Surface>& S2,
                                    const TopAbs_Orientation              Or1,
                                    const bool                            Gd1,
                                    const bool                            Gd2,
                                    const bool                            Gf1,
                                    const bool                            Gf2,
                                    const bool                            Reversed = false);

  Standard_EXPORT bool CompleteData(occ::handle<ChFiDS_SurfData>&         Data,
                                    Blend_SurfRstFunction&                Func,
                                    occ::handle<BRepBlend_Line>&          Lin,
                                    const occ::handle<Adaptor3d_Surface>& S1,
                                    const occ::handle<Adaptor3d_Surface>& S2,
                                    const TopAbs_Orientation              Or,
                                    const bool                            Reversed);

  Standard_EXPORT bool CompleteData(occ::handle<ChFiDS_SurfData>&         Data,
                                    Blend_RstRstFunction&                 Func,
                                    occ::handle<BRepBlend_Line>&          Lin,
                                    const occ::handle<Adaptor3d_Surface>& S1,
                                    const occ::handle<Adaptor3d_Surface>& S2,
                                    const TopAbs_Orientation              Or);

  Standard_EXPORT bool StoreData(occ::handle<ChFiDS_SurfData>&         Data,
                                 const AppBlend_Approx&                Approx,
                                 const occ::handle<BRepBlend_Line>&    Lin,
                                 const occ::handle<Adaptor3d_Surface>& S1,
                                 const occ::handle<Adaptor3d_Surface>& S2,
                                 const TopAbs_Orientation              Or1,
                                 const bool                            Gd1,
                                 const bool                            Gd2,
                                 const bool                            Gf1,
                                 const bool                            Gf2,
                                 const bool                            Reversed = false);

  Standard_EXPORT bool CompleteData(occ::handle<ChFiDS_SurfData>&         Data,
                                    const occ::handle<Geom_Surface>&      Surfcoin,
                                    const occ::handle<Adaptor3d_Surface>& S1,
                                    const occ::handle<Geom2d_Curve>&      PC1,
                                    const occ::handle<Adaptor3d_Surface>& S2,
                                    const occ::handle<Geom2d_Curve>&      PC2,
                                    const TopAbs_Orientation              Or,
                                    const bool                            On1,
                                    const bool                            Gd1,
                                    const bool                            Gd2,
                                    const bool                            Gf1,
                                    const bool                            Gf2);

  double                                                                            tolappangle;
  double                                                                            tolesp;
  double                                                                            tol2d;
  double                                                                            tolapp3d;
  double                                                                            tolapp2d;
  double                                                                            fleche;
  GeomAbs_Shape                                                                     myConti;
  ChFiDS_Map                                                                        myEFMap;
  ChFiDS_Map                                                                        myESoMap;
  ChFiDS_Map                                                                        myEShMap;
  ChFiDS_Map                                                                        myVFMap;
  ChFiDS_Map                                                                        myVEMap;
  occ::handle<TopOpeBRepDS_HDataStructure>                                          myDS;
  occ::handle<TopOpeBRepBuild_HBuilder>                                             myCoup;
  NCollection_List<occ::handle<ChFiDS_Stripe>>                                      myListStripe;
  ChFiDS_StripeMap                                                                  myVDataMap;
  NCollection_List<ChFiDS_Regul>                                                    myRegul;
  NCollection_List<occ::handle<ChFiDS_Stripe>>                                      badstripes;
  NCollection_List<TopoDS_Shape>                                                    badvertices;
  NCollection_DataMap<TopoDS_Shape, NCollection_List<int>, TopTools_ShapeMapHasher> myEVIMap;
  NCollection_DataMap<TopoDS_Shape, TopoDS_Shape, TopTools_ShapeMapHasher>          myEdgeFirstFace;
  bool                                                                              done;
  bool                                                                              hasresult;
  //! Where the last computation stopped (Failure), the stripe it stopped
  //! at, and each stripe's failure as its blend was computed (parallel
  //! lists); myWalkOnEdge: the last walk that failed rolled on an edge.
  FailureKind                                                                       myFailure;
  occ::handle<ChFiDS_Stripe>                                                        myFailedStripe;
  NCollection_List<occ::handle<ChFiDS_Stripe>>                                      myStripeFailed;
  NCollection_List<int>                                                             myStripeFailure;
  bool                                                                              myWalkOnEdge;
  //! While set, StartSol does not let the ball turn about the vertex at the
  //! end of the edge it rolled on (the turn is of no length there, the other
  //! contact changing face at that end, PerformSetOfSurfOnElSpine).
  mutable bool                                                                      myNoTurnAtVertex = false;
  //! The last walk of a blend rolling on an edge found no section at its
  //! start (ComputeData; reset at each step of PerformSetOfSurfOnElSpine).
  bool                                                                              myStartSectionFailed;
  //! The corner being built at a vertex (PerformFilletOnVertex), and the
  //! faulty vertices' corners (FailedCorner...; parallel to badvertices).
  CornerKind                                                                        myCorner;
  int                                                                               myCornerBlends;
  int                                                                               myCornerEdges;
  NCollection_Sequence<int>                                                         myFailedCorners;
  NCollection_Sequence<int>                                                         myFailedCornerBlends;
  NCollection_Sequence<int>                                                         myFailedCornerEdges;
  NCollection_Sequence<TCollection_AsciiString>                                     myFailedCornerMessages;
  //! Faces between the edges of two stripes whose blends overlap on them
  //! (OverlappingStripes): each stripe overflows that face across the
  //! other's edge (the stripe, the face, the edge, in parallel lists).
  NCollection_List<occ::handle<ChFiDS_Stripe>>                                      myOverlapStripes;
  NCollection_List<TopoDS_Shape>                                                    myOverlapFaces;
  NCollection_List<TopoDS_Shape>                                                    myOverlapEdges;
  //! Stripes whose blend is another's (RemoveCoincidentStripes): they
  //! stay contours, but give no faces.
  NCollection_List<occ::handle<ChFiDS_Stripe>>                                      myDroppedStripes;
  //! Stripes that roll on the contact line of an earlier stripe's blend on
  //! a face between their edges (RideOnOverlap): the stripe, the earlier
  //! stripe, the face, the contact line as an edge and the earlier blend
  //! as a face (the support of the stripe's side there), in parallel lists.
  NCollection_List<occ::handle<ChFiDS_Stripe>>                                      myRideStripes;
  NCollection_List<occ::handle<ChFiDS_Stripe>>                                      myRideOn;
  NCollection_List<TopoDS_Shape>                                                    myRideFaces;
  NCollection_List<TopoDS_Shape>                                                    myRideEdges;
  NCollection_List<TopoDS_Shape>                                                    myRideSupports;
  //! Of those, the stripes whose ball rolls tangent on the earlier blend's
  //! surface, not through its contact line (RideOnBlend).
  NCollection_List<occ::handle<ChFiDS_Stripe>>                                      myTangentRides;
  //! The riders of rides onto a corner at an end (PerformRideOnCornerAtEnd),
  //! put in the data structure after the stripes they ride on, and those
  //! stripes with them (a line shared against a stripe's way is turned).
  NCollection_List<occ::handle<ChFiDS_Stripe>>                                      myCornerRiders;
  NCollection_List<occ::handle<ChFiDS_Stripe>>                                      myCornerRides;
  //! Of those, the stripes of rides between two crossings of their contacts
  //! (RideOnBlendBetweenCrossings), both the rider and the stripe ridden on:
  //! their ends are no ends of the ride.
  NCollection_List<occ::handle<ChFiDS_Stripe>>                                      myCrossingRides;
  //! Stripes whose side may not overflow onto a face (RollsInsteadOfOverflow):
  //! that side rolls on the edge before the face (the stripe and the face,
  //! in parallel lists).
  NCollection_List<occ::handle<ChFiDS_Stripe>>                                      myRollStripes;
  NCollection_List<TopoDS_Shape>                                                    myRollFaces;
  //! Of those, the faces a side rolls before although they continue the face
  //! before them tangentially (RollsBeforeCurvedAway).
  NCollection_List<occ::handle<ChFiDS_Stripe>>                                      myRollTangentStripes;
  NCollection_List<TopoDS_Shape>                                                    myRollTangentFaces;
  //! The parts after the first of chamfers cut by the faces beyond a narrow
  //! face (ChamferCutByFacesBeyond): stripes of their own, added to the
  //! stripes once these are computed.
  NCollection_List<occ::handle<ChFiDS_Stripe>> myNarrowParts;
  //! The surface/edge inverse functions of the constant-radius roundings'
  //! walks (BRepBlend_SurfCurvConstRadInv) solve the rolling ball's
  //! equations; false: OCCT's, for the stripes of myOcctInverseStripes,
  //! computed again so where their walk failed with the rolling ones
  //! (Compute, PerformSetOfSurf). myRollingInverseWalks counts the walks
  //! that used the rolling ones.
  bool                                         myRollingInverse      = true;
  int                                          myRollingInverseWalks = 0;
  NCollection_List<occ::handle<ChFiDS_Stripe>> myOcctInverseStripes;
  //! The ends of chamfers across tangent edges (SetTangentEdges) that meet
  //! another such chamfer at a vertex on their common face, their other
  //! faces meeting at an edge there (ChFi3d_ChBuilder::ExtentTwoCorner): the
  //! stripe, its end (1 first, 2 last) and the common face, in parallel
  //! lists. Each walks on over the common face's surface past the vertex
  //! (mitcad#3163).
  NCollection_List<occ::handle<ChFiDS_Stripe>> myTangentCornerStripes;
  NCollection_List<int>                        myTangentCornerEnds;
  NCollection_List<TopoDS_Shape>               myTangentCornerFaces;
  //! The pieces of chamfers run on over a hole or a cut-out of their face
  //! and cut by the face beyond (WalkedBridgeOverGap): their contact comes
  //! back into that face across an edge of the face beyond, and the walk
  //! goes on there (StartSol, mitcad#3426).
  NCollection_List<occ::handle<ChFiDS_SurfData>> myChamferBridgePieces;
  //! The last such run ended at a section inside its faces: the next walk
  //! solves its first section (CallPerformSurf).
  bool myChamferBridgeEndInside = false;

private:
  Standard_EXPORT bool FaceTangency(const TopoDS_Edge&   E0,
                                    const TopoDS_Edge&   E1,
                                    const TopoDS_Vertex& V) const;

  //! Whether a contour stops before the next edge E1 (StopChainsAtTurns),
  //! the edges' tangents at their vertex making the angle theAngle (of
  //! opposite senses when theReversed).
  Standard_EXPORT bool StopsAtTurn(const double       theAngle,
                                   const bool         theReversed,
                                   const TopoDS_Edge& E1) const;

  //! Whether common point CP of face F lies on a concave crease between F
  //! and a face tangent to it, at a vertex where a contour was stopped at a
  //! turn: the face beyond is then the face at the end of the stripe.
  Standard_EXPORT bool EndsOnTurnCrease(const ChFiDS_CommonPoint& CP, const TopoDS_Face& F) const;

  Standard_EXPORT void PerformSetOfSurfOnElSpine(const occ::handle<ChFiDS_ElSpine>&     ES,
                                                 occ::handle<ChFiDS_Stripe>&            St,
                                                 occ::handle<BRepTopAdaptor_TopolTool>& It1,
                                                 occ::handle<BRepTopAdaptor_TopolTool>& It2,
                                                 const bool Simul = false);

  Standard_EXPORT void PerformFilletOnVertex(const int Index);

  Standard_EXPORT void PerformSingularCorner(const int Index);

  Standard_EXPORT void PerformOneCorner(const int Index, const bool PrepareOnSame = false);

  Standard_EXPORT void IntersectMoreCorner(const int Index);

  Standard_EXPORT void PerformMoreSurfdata(const int Index);

  Standard_EXPORT void PerformIntersectionAtEnd(const int Index);

  //! Two stripes ending at vertex Index on one line from either side, one
  //! along a knife edge (its faces meeting tangentially with opposite
  //! normals) and the other along an edge whose faces meet at an angle,
  //! with one face in common (a bite cut part of the way along a wall): the
  //! ball jumps there, from two radii into the wedge to the corner, the
  //! blends do not meet, and no corner joins them. Throws Standard_Failure
  //! saying so; returns, doing nothing, elsewhere (mitcad#1988).
  Standard_EXPORT void RefuseKnifeEndsOnLine(const int Index) const;

  //! Two fillets ending alone at the two vertices of a sharp edge whose
  //! contacts on it overlap: their blends are mitred (the end at the later
  //! vertex makes both). True when the end at vertex Index is made so.
  Standard_EXPORT bool PerformMitredEnd(const int Index);

  Standard_EXPORT void ExtentAnalyse();

  Standard_EXPORT bool FindFace(const TopoDS_Vertex&      V,
                                const ChFiDS_CommonPoint& P1,
                                const ChFiDS_CommonPoint& P2,
                                TopoDS_Face&              Fv) const;

  Standard_EXPORT bool FindFace(const TopoDS_Vertex&      V,
                                const ChFiDS_CommonPoint& P1,
                                const ChFiDS_CommonPoint& P2,
                                TopoDS_Face&              Fv,
                                const TopoDS_Face&        Favoid) const;

  Standard_EXPORT bool MoreSurfdata(const int Index) const;

  Standard_EXPORT bool StartSol(const occ::handle<ChFiDS_Spine>&    Spine,
                                occ::handle<BRepAdaptor_Surface>&   HS,
                                gp_Pnt2d&                           P,
                                occ::handle<BRepAdaptor_Curve2d>&   HC,
                                double&                             W,
                                const occ::handle<ChFiDS_SurfData>& SD,
                                const bool                          isFirst,
                                const int                           OnS,
                                occ::handle<BRepAdaptor_Surface>&   HSref,
                                occ::handle<BRepAdaptor_Curve2d>&   HCref,
                                bool&                               RecP,
                                bool&                               RecS,
                                bool&                               RecRst,
                                bool&                               C1Obst,
                                occ::handle<BRepAdaptor_Surface>&   HSbis,
                                gp_Pnt2d&                           Pbis,
                                const bool                          Decroch,
                                const TopoDS_Vertex&                Vref) const;

  Standard_EXPORT void StartSol(const occ::handle<ChFiDS_Stripe>&      S,
                                const occ::handle<ChFiDS_ElSpine>&     HGuide,
                                occ::handle<BRepAdaptor_Surface>&      HS1,
                                occ::handle<BRepAdaptor_Surface>&      HS2,
                                occ::handle<BRepTopAdaptor_TopolTool>& I1,
                                occ::handle<BRepTopAdaptor_TopolTool>& I2,
                                gp_Pnt2d&                              P1,
                                gp_Pnt2d&                              P2,
                                double&                                First) const;

  //! Start solution of a stripe whose contact lines leave the faces of its
  //! edges at once (edge overflow), on one side or both, across boundary
  //! edges: on each such side the blend touches a face beyond (one or
  //! more narrow faces away) or, on one side at most, rolls on the
  //! boundary edge before a face it cannot touch. Returns -1 when no start
  //! is found, else the side that rolls on an edge: 0 none (HS1/HS2 and
  //! P1/P2 updated), 1 or 2 (HC, HSref, HCref and W of that side as
  //! StartSol gives them for an obstacle; the result is a mask of the
  //! sides, 3 never given).
  //! Only starts past the guide parameter theAfter are taken (the next
  //! start, where the first walk from one failed at once).
  Standard_EXPORT int StartSolOverflow(const occ::handle<ChFiDS_Stripe>&      S,
                                       const occ::handle<ChFiDS_ElSpine>&     HGuide,
                                       occ::handle<BRepAdaptor_Surface>&      HS1,
                                       occ::handle<BRepAdaptor_Surface>&      HS2,
                                       occ::handle<BRepTopAdaptor_TopolTool>& I1,
                                       occ::handle<BRepTopAdaptor_TopolTool>& I2,
                                       gp_Pnt2d&                              P1,
                                       gp_Pnt2d&                              P2,
                                       double&                                First,
                                       occ::handle<BRepAdaptor_Curve2d>&      HC1,
                                       occ::handle<BRepAdaptor_Surface>&      HSref1,
                                       occ::handle<BRepAdaptor_Curve2d>&      HCref1,
                                       double&                                W1,
                                       occ::handle<BRepAdaptor_Curve2d>&      HC2,
                                       occ::handle<BRepAdaptor_Surface>&      HSref2,
                                       occ::handle<BRepAdaptor_Curve2d>&      HCref2,
                                       double&                                W2,
                                       const double                           theAfter = -1.e100) const;

  //! Finds the stripes whose blends overlap on a face between their edges
  //! (each one's contact on that face lies beyond the other's) all along
  //! and records them (myOverlapStripes): such a face is narrower than the
  //! two roundings, which overflow it across each other's edge. Returns
  //! the stripes to compute again.
  Standard_EXPORT NCollection_List<occ::handle<ChFiDS_Stripe>> OverlappingStripes();

  //! The edge across which stripe S overflows face F (an overlap found by
  //! OverlappingStripes), or a null edge.
  Standard_EXPORT TopoDS_Edge OverlapEdge(const occ::handle<ChFiDS_Stripe>& S,
                                          const TopoDS_Face&                F) const;

  //! Drops the stripes whose blend lies on another stripe's (the same two
  //! faces, the same contact curves): edges of a face narrower than their
  //! roundings, whose balls both overflow onto the faces beyond it. The
  //! vertices are given the corners of the stripes kept.
  Standard_EXPORT void RemoveCoincidentStripes();

  //! Two stripes made one blend over the face between their edges
  //! (OverlappingStripes) whose computations differ at their ends: one of
  //! them a single piece on the two faces beyond that face that runs out
  //! on edges at both its ends (both contacts cut by the faces at the
  //! ends) takes the other's place, which is dropped with its corners.
  //! Returns whether any was dropped.
  Standard_EXPORT bool DropOverlapsRunOutByOther();

  //! Two stripes A (the earlier) and B whose blends overlap on face F and
  //! cannot be made one (their recomputation overflowing F failed): A is
  //! computed again on the faces of its edge, and B rolls on A's contact
  //! line on F (its ball touches B's other face and passes through that
  //! line; F vanishes between them). Returns false when either fails.
  Standard_EXPORT bool RideOnOverlap(const occ::handle<ChFiDS_Stripe>& A,
                                     const occ::handle<ChFiDS_Stripe>& B,
                                     const TopoDS_Face&                F);

  //! Two stripes A and B whose blends overlap on face F, narrower than both
  //! roundings, where B's ball can roll tangent on A's blend (B the smaller
  //! of two roundings of a kind, or a rounding of the other kind): A is
  //! computed on the faces of its edge, and B between its other face and
  //! A's blend surface (a face made of it); A's contact on F becomes B's
  //! contact on A's blend, which trims A, and F vanishes between them
  //! (ApplyRides). Returns false when either fails.
  Standard_EXPORT bool RideOnBlend(const occ::handle<ChFiDS_Stripe>& A,
                                   const occ::handle<ChFiDS_Stripe>& B,
                                   const TopoDS_Face&                F);

  //! Whether a tangent ride (RideOnBlend) may end at vertex V of stripe S,
  //! F the face between the two roundings: V holds S alone, or S and one
  //! other stripe whose edge at V does not bound F, at a vertex of three
  //! edges (PerformTwoCornerAtRideEnd).
  Standard_EXPORT bool rideEndCornerAllowed(const TopoDS_Vertex&              V,
                                            const occ::handle<ChFiDS_Stripe>& S,
                                            const TopoDS_Face&                F) const;

  //! Whether stripe S rolls tangent on another stripe's blend (RideOnBlend).
  Standard_EXPORT bool IsTangentRide(const occ::handle<ChFiDS_Stripe>& S) const;

  //! Whether another stripe rolls tangent on stripe S's blend (RideOnBlend).
  Standard_EXPORT bool IsTangentRideOn(const occ::handle<ChFiDS_Stripe>& S) const;

  //! Two stripes A and B whose contacts on face F cross once, inside both
  //! (F narrower than the two roundings from the crossing to an end), where
  //! B's ball can roll tangent on A's blend (as RideOnBlend): B rides on A's
  //! blend from that end to the crossing and runs on F beyond it; A is split
  //! at the crossing, its piece of the ride cut by B's contact on its blend.
  //! Returns false (the stripes as they were) where it is not made so.
  //! Two stripes A and B whose contacts on face F cross twice, inside both
  //! (F narrower than the two roundings between the crossings only), where
  //! B's ball can roll tangent on A's blend: B rides on A's blend between
  //! the crossings and runs on F beyond them; A is split at both, its piece
  //! between them cut by B's contact on its blend. Returns false (the
  //! stripes as they were) where it is not made so.
  Standard_EXPORT bool RideOnBlendBetweenCrossings(const occ::handle<ChFiDS_Stripe>& A,
                                                   const occ::handle<ChFiDS_Stripe>& B,
                                                   const TopoDS_Face&                F);

  Standard_EXPORT bool RideOnBlendPart(const occ::handle<ChFiDS_Stripe>& A,
                                       const occ::handle<ChFiDS_Stripe>& B,
                                       const TopoDS_Face&                F);

  //! Finds the stripes whose side overflowed a narrow face of their edge
  //! onto a face beyond and whose contact there lies across another
  //! stripe's contact on that face (nearer to that stripe's edge than its
  //! own contact): the two blends would run into each other there. Each
  //! such side rolls on the edge before that face instead (myRollStripes).
  //! Returns the stripes to compute again.
  Standard_EXPORT NCollection_List<occ::handle<ChFiDS_Stripe>> RollsInsteadOfOverflow();

  //! Whether stripe S's side may not overflow onto face F
  //! (RollsInsteadOfOverflow).
  Standard_EXPORT bool RollsBefore(const occ::handle<ChFiDS_Stripe>& S, const TopoDS_Shape& F) const;

  //! For a stripe whose walk failed: the faces beyond a face of its edges,
  //! across an edge of that face within the rounding's reach where they
  //! continue it tangentially, that curve away from the ball as fast as the
  //! ball's own sphere or faster (the ball cannot touch them but at its
  //! contact; another rounding of that radius or less made them): each such
  //! side rolls on the edge before them instead (myRollStripes, also
  //! myRollTangentStripes). Returns whether any was found.
  Standard_EXPORT bool RollsBeforeCurvedAway(const occ::handle<ChFiDS_Stripe>& S);

  //! Whether stripe S's side rolls before face F although F continues the
  //! face before it tangentially (RollsBeforeCurvedAway).
  Standard_EXPORT bool RollsBeforeTangent(const occ::handle<ChFiDS_Stripe>& S, const TopoDS_Shape& F) const;

  //! The same for the stripe of spine Sp.
  Standard_EXPORT bool RollsBeforeTangent(const occ::handle<ChFiDS_Spine>& Sp, const TopoDS_Shape& F) const;

  //! Once the corners are computed: each stripe that rolls on another's
  //! contact line (RideOnOverlap) and that other meet on the line, their
  //! sides on each other's surface; the face they shared is left without
  //! contact lines.
  Standard_EXPORT void ApplyRides();

  //! Whether stripe S rolls on another stripe's contact line
  //! (RideOnOverlap): the face, the line as an edge, the other blend as a
  //! face.
  Standard_EXPORT bool RideOf(const occ::handle<ChFiDS_Stripe>& S,
                              TopoDS_Face&                      F,
                              TopoDS_Edge&                      E,
                              TopoDS_Face&                      Support) const;

  //! Whether the common point of SurfData SD at its start or end on side
  //! ons lies on an edge of a face at the vertex Bout ending the spine.
  Standard_EXPORT bool ObstacleAtSpineEnd(const occ::handle<ChFiDS_SurfData>& SD,
                                          const bool                          isFirst,
                                          const int                           ons,
                                          const TopoDS_Vertex&                Bout) const;

  //! A walk between two faces whose contact on side ons reached an edge E of
  //! its face N where the face beyond, B, continues N tangentially but the
  //! ball cannot touch it (a hole or a cut-out of N whose rim is rounded
  //! more sharply than the ball): the blend is walked on over N's surface
  //! (unbounded) from the end of Ref, the last piece, up to where the
  //! contact comes back into N across an edge of B, and that piece is cut
  //! by B (as an analytic blend over a hole is). On success Pieces holds the
  //! cut pieces in the order of the spine (one per stretch walked: the
  //! other contact may cross a seam or pass onto a tangent face on the way)
  //! and W the spine parameter where the contact comes back.
  Standard_EXPORT bool WalkedBridgeOverGap(const occ::handle<ChFiDS_Stripe>&       Stripe,
                                           const occ::handle<ChFiDS_ElSpine>&      HGuide,
                                           const occ::handle<ChFiDS_SurfData>&     Ref,
                                           const occ::handle<ChFiDS_SurfData>&     EndRef,
                                           const bool                              Forward,
                                           const int                               ons,
                                           const occ::handle<BRepAdaptor_Surface>& HSo,
                                           const gp_Pnt2d&                         Po,
                                           const double                            Start,
                                           const double                            Target,
                                           const double                            MaxStep,
                                           const double                            Fleche,
                                           NCollection_Sequence<occ::handle<ChFiDS_SurfData>>& Pieces,
                                           TopoDS_Face&                            B,
                                           double&                                 W);

  //! A chamfer whose computation failed where its contact on one side
  //! reached an edge of its face B into a face beyond at an angle (B
  //! narrower than the chamfer): computed again with B's surface unbounded
  //! and cut by the faces beyond B (ChamferCutByFacesBeyond). Returns true
  //! when the stripe was computed so.
  Standard_EXPORT bool ChamferOverNarrowFace(const occ::handle<ChFiDS_Stripe>& Stripe);

  //! A chamfer whose contour StopChainsAtTurns stopped at the vertex at an
  //! end of the spine: the end edge's analytic blend runs on past that
  //! vertex, cut by the face beyond the crease, up to where its other
  //! contact reaches that face, and the stripe ends in a point there.
  //! Returns true when the stripe was changed.
  Standard_EXPORT bool ChamferEndPastTurnStop(const occ::handle<ChFiDS_Stripe>& Stripe, const bool isFirst);

  //! The chamfer of Stripe, computed with its side ons on face B's surface
  //! unbounded, where its contact there runs beyond B: the material it adds
  //! is kept only under the faces beyond B (their surfaces extended), which
  //! grow down to it, and where none of it is left they meet the chamfer's
  //! other face directly. Returns false when that cannot be made.
  Standard_EXPORT bool ChamferCutByFacesBeyond(const occ::handle<ChFiDS_Stripe>& Stripe,
                                               const int                         ons,
                                               const TopoDS_Face&                B);

  //! A rounding whose walk crossed a slight concave crease E (its faces'
  //! normals between a hundredth and a tenth of a radian apart, which the
  //! walk takes for tangent) by rolling on E between the analytic blend A of
  //! the edge before E's face C and the piece W walked on E's other face B:
  //! the material the blends take away is kept outside C's material
  //! instead. A runs on past its end, cut by C and by W's other face T up to
  //! where those cuts meet; W is cut by C from where its contact crosses E
  //! up to where its other contact leaves C's material; the pieces between
  //! are dropped, and C grows up to T between the two cuts. The stripe is
  //! split there into parts ending in points (stripes of their own after
  //! the first, myNarrowParts). Returns true when the stripe was changed.
  Standard_EXPORT bool RoundingOverSlightCreases(const occ::handle<ChFiDS_Stripe>& Stripe);

  //! A walked blend whose contact on one face leaves it across an edge into
  //! the face at an end of the spine before that end: the blend is walked
  //! on over that face's surface and cut by the face at the end up to where
  //! its other contact reaches it; the stripe then ends in a point there.
  //! Returns true when the stripe was changed.
  Standard_EXPORT bool WalkedCutToEnd(const occ::handle<ChFiDS_Stripe>& Stripe, const bool isFirst);

  //! WalkedCutToEnd for a blend rolling on an edge, whose contact on the face
  //! leaves it across an edge into the face beyond the edge it rolls on, which
  //! holds the end of the spine: the blend is walked on over the face's surface
  //! until the ball reaches the face beyond beside the edge it rolls on, and that
  //! piece is cut by the face beyond; the stripe ends in a point there.
  Standard_EXPORT bool RolledCutToEnd(const occ::handle<ChFiDS_Stripe>& Stripe, const bool isFirst);

  //! An end of a stripe whose last piece rolls on an edge Er of a face B and
  //! whose contact on the other side, on face N, runs off N across an edge A
  //! into a face Fa near the spine's end vertex V (of N, the face across Er
  //! and the face at the end, Be): the blend is walked again with N's surface
  //! unbounded up to where its ball comes tangent to B, run on along its
  //! tangents and cut there by Fa, Be and B, which grow up to it; the end is
  //! made with no corner at V. Returns false, changing nothing, for other
  //! ends.
  Standard_EXPORT bool RolledEndCutByEndFace(const occ::handle<ChFiDS_Stripe>& Stripe, const bool isFirst);

  //! An OnSame end at a vertex of three edges whose walk past the vertex
  //! stopped where the contact on one face left it across an edge away from
  //! the face at the end, the other contact short of its edge with that
  //! face: the blend is walked again with the first face's surface
  //! unbounded, up to where the other contact reaches that edge, so that the
  //! corner cuts it by the face at the end. Returns true when the stripe was
  //! changed.
  Standard_EXPORT bool WalkedOnSameToEndFace(const occ::handle<ChFiDS_Stripe>& Stripe, const bool isFirst);

  //! A stripe of one blend rolling on an edge of its face from one OnSame end
  //! of the spine to the other, whose walk stopped on the seam of the other
  //! side's face short of where the ball comes tangent to the edge's face at
  //! an end: the blend is walked again with that face's surface unbounded, so
  //! that it reaches those points at both ends (the corners cut it there).
  Standard_EXPORT bool RolledEndToEndAcrossSeam(const occ::handle<ChFiDS_Stripe>& Stripe);

  //! A stripe whose walk was split where a contact crossed the seam of its
  //! face within reach of an end (isFirst: the first end), the end piece no
  //! longer than twice the blend's width: the end piece and the one before
  //! it are walked again as one blend with that face's surface unbounded,
  //! and the blend is split at the seam into two pieces on its one surface
  //! (one face, its contact on that face split at the seam), so that the
  //! end's cut and corner, which may reach back across the seam, lie on one
  //! surface. Returns true when the stripe was changed.
  Standard_EXPORT bool WalkedAcrossSeamAtEnd(const occ::handle<ChFiDS_Stripe>& Stripe, const bool isFirst);

  //! As WalkedAcrossSeamAtEnd where the piece before the end piece is
  //! analytic: its surface and contacts are carried on to the end piece's end
  //! and split back from the seam into two pieces on that surface. Returns
  //! true when the stripe was changed.
  Standard_EXPORT bool AnalyticAcrossSeamAtEnd(const occ::handle<ChFiDS_Stripe>& Stripe, const bool isFirst);

  //! A blend rolling on a straight edge whose vertices lie on the faces at the
  //! ends of the spine, the stripe going on past the edge's ends: the blend is
  //! walked again rolling on the edge's line up to the spine's ends, where the
  //! faces at the ends cut it.
  Standard_EXPORT bool RolledOnProlongedEdge(const occ::handle<ChFiDS_Stripe>& Stripe);

  //! RolledOnProlongedEdge at one end (isFirst) of a stripe whose walk
  //! stopped where its blend reached the vertex of the straight edge it
  //! rolls on on a face that holds the spine's end vertex: the end piece is
  //! walked again rolling on the edge's line up to the guide's end, where
  //! that face cuts it.
  Standard_EXPORT bool RolledOnProlongedEdgeAtEnd(const occ::handle<ChFiDS_Stripe>& Stripe, const bool isFirst);

  //! The corner at a vertex of more than three edges where a lone stripe's
  //! blend rolls on an edge prolonged past its vertex, which lies on a face
  //! at the end: built as an OnSame end. Returns false for other corners.
  Standard_EXPORT bool PerformRolledPastEnd(const int Index);

  //! The end of a lone stripe at a vertex where the face at the end goes on
  //! tangentially, across an edge at the vertex, from one of the faces of
  //! the spine's edge (OnSame), so that its surface only touches the blend
  //! there: where that surface, followed back along the stripe, cuts
  //! the blend across from one contact to the other (both contacts passing
  //! from its solid's side to the outside), the blend ends at that cut, the
  //! edge under it stays sharp from there to the vertex, and a face on that
  //! surface closes the end up to the point where the surface crosses the
  //! edge (a corner stripe). Returns false, changing nothing, where there is
  //! no such cut.
  Standard_EXPORT bool PerformCapAtTangentEndFace(const int Index);

  //! The end of a lone stripe at a vertex where the contact on one face
  //! (Fs, a plane) reaches that face's edge Ee with the face at the end, a
  //! plane strip narrower than a tenth of the radius, beyond which a face
  //! of Fs's direction lies a step of the strip's width into the material
  //! (Fb): the other face (Fop) a plane square to Fs and to Ee. The blend ends at
  //! the section through the vertex, and its ball turns on about its
  //! contact's end point on Ee (a torus, a corner stripe) until it lies in
  //! Fs's plane, cut by Fb; the strip keeps the section's part over it.
  //! Returns false, changing nothing, where the end is not such.
  Standard_EXPORT bool PerformPivotAtStepEnd(const int Index);

  //! The end of a lone stripe at a vertex where its end piece ends at the
  //! section through a point P of an edge L of one of its faces (Fs), both
  //! contacts inside their faces: L a line square to the other face, a
  //! plane, at a slight crease between Fs and a face Fk beyond it. The ball
  //! turns on about L at P while touching the plane (a horn torus, a corner
  //! stripe, before the stripe at its first end), cut by the faces it meets
  //! up to the plane. Also where the vertex is L's own end on the plane and
  //! Fk, a plane through L, the face at the end, at any convex crease short
  //! of a right angle (P then R from the vertex on L), where the end piece
  //! runs on past the section and Fk's cut of it there leaves Fk (another
  //! face of the solid lies beyond Fk's plane): the piece is cut back to the
  //! section, and the ball turns on past it until its centre lies in Fk's
  //! plane, Fk cut along its circle there. Returns false, changing nothing,
  //! where the end is not such.
  Standard_EXPORT bool PerformPivotAboutCreaseAtEnd(const int Index);

  //! Contours of constant radius R whose tangent chain runs round a wall's
  //! convex corner rounded with less than R (an edge between a plane U and
  //! a cylinder K of radius below R, between two lines of the chain whose
  //! other faces are planes tangent to K, one of them square to the other
  //! line): no ball rolls round such a corner. The contour is split there
  //! into contours that end at the corner's edge (status ChFiDS_Tangent),
  //! that edge left out; PerformTightCorners builds the corners.
  Standard_EXPORT void SplitAtTightCorners();

  //! The corners SplitAtTightCorners made: the blends of both lines end
  //! where their axes cross, each cut by a vertex blend that the ball's
  //! centre there spans to the corner's cylinder turned about the other
  //! line's axis until it is square to U (a torus); see ChFi3d_TightCorner.
  //! Returns false where a corner cannot be built.
  Standard_EXPORT bool PerformTightCorners();

  //! The ends SplitAtTightCorners made at a corner whose other wall's edge
  //! with U is obtuse walk on past their vertex by two radii, so that the
  //! contacts reach the corner's own ball (mitcad#1426).
  Standard_EXPORT void ExtendAtTightObtuseCorners();

  //! One corner of PerformTightCorners whose other wall Wo's edge with U is
  //! obtuse (mitcad#1426): the ball of R touching U and both walls lies
  //! clear of K, and K (the ball of its radius rolling between Wp and Wo)
  //! rolls on between Wo and the blend along Wp, then between the two
  //! blends down to where their contacts on U meet: a strip and a triangle
  //! as PerformTightConcaveCorners builds. SP's end (FirstP) runs along Wp,
  //! SO's along Wo; the corners go to Corners. Returns false where the
  //! corner cannot be built.
  Standard_EXPORT bool PerformTightObtuseCorner(const occ::handle<ChFiDS_Stripe>&             SP,
                                                const bool                                    FirstP,
                                                const occ::handle<ChFiDS_Stripe>&             SO,
                                                const bool                                    FirstO,
                                                const TopoDS_Edge&                            Ek,
                                                const TopoDS_Face&                            U,
                                                const TopoDS_Face&                            K,
                                                const TopoDS_Face&                            Wp,
                                                const TopoDS_Face&                            Wo,
                                                NCollection_List<occ::handle<ChFiDS_Stripe>>& Corners);

  //! Concave contours of constant radius R whose tangent chain runs through
  //! an arc between the chain's face U and a cylinder K of radius below R
  //! whose axis lies on the ball's side (a wall's concave corner tighter
  //! than the ball), K tangent along its edges to the faces of the chain's
  //! edges before and after the arc: no ball touches K. The contour is split
  //! there into contours that end at the arc's vertices (status
  //! ChFiDS_Tangent), the arc left out; PerformTightConcaveCorners builds
  //! the corners (mitcad#1371).
  Standard_EXPORT void SplitAtTightConcaveArcs();

  //! The ends of contours at such an arc (two contours of one radius ending
  //! at its two vertices, as SplitAtTightConcaveArcs leaves them) walk on
  //! past their vertex until the contact on the wall reaches the arc: by two
  //! radii at least. Other ends are left as they are.
  Standard_EXPORT void ExtendAtTightConcaveArcs();

  //! The corners SplitAtTightConcaveArcs made: K is itself a rolling ball of
  //! its radius between the two walls; that ball rolls on down between the
  //! wall and the blend whose end on its wall is the higher, then between
  //! the two blends, until their contacts on U meet at P, where the ball of
  //! radius R touches U and both walls and the two blends touch. The blends
  //! are cut along that ball's contacts, K along its section at the higher
  //! end, and the ball's faces (a strip, and a triangle with its apex at P)
  //! close the corner. Returns false where a corner cannot be built.
  Standard_EXPORT bool PerformTightConcaveCorners();

  //! Convex contours of constant radius R whose chain ends past a line Ex
  //! between two planes A and B in a mitre Em, where two earlier convex
  //! roundings of radius rk below R (cylinders tangent to A and B along
  //! their edges at Ex's end V) meet up to a plane T square to Ex: no ball
  //! of R rolls over the mitre (it would touch both cylinders from inside).
  //! The contour ends at V (status ChFiDS_Tangent), the mitre left out;
  //! PerformConvexMitreCorners builds the corners (mitcad#1414).
  Standard_EXPORT void SplitAtConvexMitres();

  //! The corners SplitAtConvexMitres made: the ball of rk rolling between
  //! the blend's end section at V and T, a torus about the blend's axis
  //! from one rounding's section to the other's. The roundings are cut
  //! along those sections and T along the torus's contact. Returns false
  //! where a corner cannot be built.
  Standard_EXPORT bool PerformConvexMitreCorners();

  //! Two ends of blends of one radius on the same two faces, of two stripes
  //! (or the two ends of one, a chain round a loop broken by C, each end on
  //! a piece of its own, mitcad#2970)
  //! whose balls are one ball rolling over a narrow face C between them (a
  //! strip that breaks the edge chain, its edges with the common face under
  //! the ball): the blend of one end is walked again from a section of its
  //! end piece, over the surface of the other face (N) unbounded, past where
  //! its contact leaves N across an edge of C and comes back across one, up
  //! to a section of the other end's blend beyond the cut, where the two ends
  //! meet as free ends. C cuts that blend along their intersection: the
  //! walked blend is one face whose side, between the points where the
  //! contact leaves N and comes back, is that cut (which may reach back
  //! along the blend beyond those points: a notch). Where the contact
  //! stays on N all the way instead and C pokes through the walked blend
  //! (a closed curve of their intersection, C wholly beyond the walk's
  //! start), the walked blend is one face up to a section beyond C and the
  //! other end, holed by PierceBlends. C is the face across the arc an
  //! end's contact on N ends on or, where none is between the vertices,
  //! across an edge of N, holding both. Stripes whose edges lie between Fo
  //! and a narrow face under another stripe's ball are dropped.
  //! Returns true when stripes were joined or dropped.
  Standard_EXPORT bool JoinOverNarrowFaces();

  //! One pair of ends of JoinOverNarrowFaces: SA's end (aFirst) on faces N
  //! (its side ons) and Fo, SB's end (bFirst, N on its side onsB), the
  //! narrow face C between them. For a chamfer's notch whose wall is two
  //! faces on one surface (a hole's wall split at its seam line), C is the
  //! one at A's vertex and C2 the one at B's (mitcad#3426).
  Standard_EXPORT bool JoinOverNarrowFace(const occ::handle<ChFiDS_Stripe>& SA,
                                          const bool                        aFirst,
                                          const int                         ons,
                                          const occ::handle<ChFiDS_Stripe>& SB,
                                          const bool                        bFirst,
                                          const int                         onsB,
                                          const TopoDS_Face&                N,
                                          const TopoDS_Face&                Fo,
                                          const TopoDS_Face&                C,
                                          const TopoDS_Face&                C2 = TopoDS_Face());

  //! JoinOverNarrowFace with the walk started at a section of SA's end
  //! piece: its points csO on Fo and csN on N, their parameters tsO and tsN
  //! on its contacts, its spine parameter W0 (its near end where whole).
  Standard_EXPORT bool JoinOverNarrowFaceFrom(const occ::handle<ChFiDS_Stripe>& SA,
                                              const bool                        aFirst,
                                              const int                         ons,
                                              const occ::handle<ChFiDS_Stripe>& SB,
                                              const bool                        bFirst,
                                              const int                         onsB,
                                              const TopoDS_Face&                N,
                                              const TopoDS_Face&                Fo,
                                              const TopoDS_Face&                C,
                                              const bool                        whole,
                                              const double                      tsO,
                                              const double                      tsN,
                                              const ChFiDS_CommonPoint&         csO,
                                              const ChFiDS_CommonPoint&         csN,
                                              const double                      W0,
                                              const TopoDS_Face&                C2 = TopoDS_Face());

  //! The blend of stripe St pierced by a face C of the solid: an edge of a
  //! face Fo of the blend, between Fo and C, lies under the blend (as for
  //! the stripes JoinOverNarrowFaces drops), and C's surface cuts the
  //! blend's surface in a closed curve inside it, every edge of C under the
  //! blend. The blend's face has a hole there, and C keeps its part inside
  //! the curve (the lens of C standing out through the blend). Called once
  //! St is in the data structure.
  Standard_EXPORT void PierceBlends(const occ::handle<ChFiDS_Stripe>& St);

  //! Pieces of stripe St whose contact on a face N crossed an edge of N
  //! with a face C tangent to it and came back across one (N narrower than
  //! the contact there, the walk taking C for N in between): walked again
  //! on N's surface unbounded, as the stored designs' roundings do, and cut
  //! by C between the crossings (the ball does not roll onto C). Only where
  //! the contact then lies off C's surface by a tenth of the radius at most.
  Standard_EXPORT void KeepFacesAcrossTangentEdges(const occ::handle<ChFiDS_Stripe>& St);

  //! One run of KeepFacesAcrossTangentEdges: pieces i to j of St, N and Fo
  //! the faces of pieces i and j (N on side ons), C the face of the pieces
  //! between on that side.
  Standard_EXPORT bool KeepFaceAcrossTangentEdge(const occ::handle<ChFiDS_Stripe>& St,
                                                 const int                         i,
                                                 const int                         j,
                                                 const int                         ons,
                                                 const TopoDS_Face&                N,
                                                 const TopoDS_Face&                Fo,
                                                 const TopoDS_Face&                C);

  //! Two stripe ends of one radius on the same face Fo and on faces of one
  //! plane, at the vertices of a corner of the solid that interrupts their
  //! edges (a face holding both vertices): one blend walked from the one to
  //! the other with the plane unbounded, cut by the corner's faces, which
  //! grow up to it. Returns true when stripes were joined.
  Standard_EXPORT bool JoinAcrossCorners();

  //! One pair of ends of JoinAcrossCorners: SA's end (aFirst) from its piece
  //! iA on (side ons) NA and Fo, SB's end (bFirst) from its piece iB on
  //! (side onsB) NB and Fo, the corner's face C.
  Standard_EXPORT bool JoinAcrossCorner(const occ::handle<ChFiDS_Stripe>& SA,
                                        const bool                        aFirst,
                                        const int                         iA,
                                        const int                         ons,
                                        const occ::handle<ChFiDS_Stripe>& SB,
                                        const bool                        bFirst,
                                        const int                         iB,
                                        const int                         onsB,
                                        const TopoDS_Face&                NA,
                                        const TopoDS_Face&                NB,
                                        const TopoDS_Face&                Fo,
                                        const TopoDS_Face&                C);

  //! Two stripes of one radius R ending at a vertex V, where one (B) runs
  //! on into the ball of an earlier rounding of radius R (a tube whose
  //! axis runs through the ball's centre, so that the ball stays put
  //! there) and the other (A) ends on two planes W and T that ball touches:
  //! A's blend between W and T, a cylinder about the line of the centres
  //! R from both, run on to the section through that ball's centre C
  //! (which lies on that line) is a section of B at C. A is run on to that
  //! section and B cut back to it; the two ends meet there as free ends,
  //! the faces about V between them under the ball (mitcad#1427). Returns
  //! true when stripes were joined.
  Standard_EXPORT bool JoinAtStillBalls();

  //! One pair of ends of JoinAtStillBalls: SA's end (aFirst) and SB's end
  //! (bFirst), both at the vertex V.
  Standard_EXPORT bool JoinAtStillBall(const occ::handle<ChFiDS_Stripe>& SA,
                                       const bool                        aFirst,
                                       const occ::handle<ChFiDS_Stripe>& SB,
                                       const bool                        bFirst);

  //! Stripes failed in theBad that round the concave edge of a lens (a face
  //! of two edges, the other convex and rounded too, both with constant
  //! radii): such pairs are taken out of the stripes (and out of theBad)
  //! while the other stripes are computed, for FinishLensRoundings.
  Standard_EXPORT void DeferLensRoundings(NCollection_List<occ::handle<ChFiDS_Stripe>>& theBad);

  //! The deferred lens pairs joined with an S-shaped section where theDone
  //! (JoinLensPair), and put back into the stripes in their order; where
  //! not, the concave stripes are bad again and theDone false.
  Standard_EXPORT void FinishLensRoundings(bool& theDone);

  //! The roundings of lens L's concave edge (stripe Sc, between L and Fs)
  //! and convex edge (stripe Sv, between L and F1): the concave ball rolls
  //! on the convex edge touching Fs, the convex ball touches F1 and the
  //! concave blend's surface (the pipe round the concave balls' centres)
  //! from outside; L is consumed. The concave blend's face lies between its
  //! contact on Fs and the convex blend's contact on it; where the convex
  //! blend passes beyond that contact, Fs cuts it. Returns true when the
  //! stripes are computed so.
  Standard_EXPORT bool JoinLensPair(const occ::handle<ChFiDS_Stripe>& Sc,
                                    const occ::handle<ChFiDS_Stripe>& Sv,
                                    const TopoDS_Face&                L);

  //! Whether S1 and S2 are the two stripes of a lens joined by
  //! FinishLensRoundings (their blends meet along a common curve, not to
  //! be intersected).
  Standard_EXPORT bool IsLensPair(const occ::handle<ChFiDS_Stripe>& S1,
                                  const occ::handle<ChFiDS_Stripe>& S2) const;

  Standard_EXPORT void ConexFaces(const occ::handle<ChFiDS_Spine>&  Sp,
                                  const int                         IEdge,
                                  occ::handle<BRepAdaptor_Surface>& HS1,
                                  occ::handle<BRepAdaptor_Surface>& HS2) const;

  //! Assign to tolesp parameter minimal value of spine's tolesp if it is less
  //! than default initial value.
  Standard_EXPORT void UpdateTolesp();

  TopoDS_Shape                   myShape;
  double                         angular;
  NCollection_List<TopoDS_Shape> myGenerated;
  TopoDS_Shape                   myShapeResult;
  TopoDS_Shape                   badShape;
  //! StopChainsAtTurns: whether it was called, its edges, and the vertices
  //! where it stopped a contour.
  bool                                                   myStopAtTurns = false;
  bool                                                   myTangentEdges = false;
  NCollection_Map<TopoDS_Shape, TopTools_ShapeMapHasher> myTurnThrough;
  NCollection_Map<TopoDS_Shape, TopTools_ShapeMapHasher> myTurnStops;
  //! StopChainsAtEndsOf: its edges, and the vertices where a contour
  //! stopped at their end although the next edge continued it tangentially.
  NCollection_Map<TopoDS_Shape, TopTools_ShapeMapHasher> myEndStopEdges;
  NCollection_Map<TopoDS_Shape, TopTools_ShapeMapHasher> myTangentStops;
  //! Lens pairs (DeferLensRoundings): the concave stripes, the convex ones
  //! and the lenses in parallel lists; the stripes in their order before;
  //! whether FinishLensRoundings joined them.
  NCollection_List<occ::handle<ChFiDS_Stripe>> myLensConcave;
  NCollection_List<occ::handle<ChFiDS_Stripe>> myLensConvex;
  NCollection_List<TopoDS_Shape>               myLensFaces;
  NCollection_List<occ::handle<ChFiDS_Stripe>> myLensOrder;
  bool                                         myLensJoined = false;
  //! Spines walked again, at their first ([0]) or last ([1]) end, with the
  //! ball rolling on a convex edge into a face at that end
  //! (ChFi3d_RollsOnEndEdge) where the walk had gone on over the surface
  //! beyond that edge and did not close on that face (PerformSetOfSurf;
  //! ChFi3d_RolledOnEndEdgeCutAtTurn).
  NCollection_List<occ::handle<ChFiDS_Spine>> myRollEndEdgeSpines[2];
};

#endif // _ChFi3d_Builder_HeaderFile
