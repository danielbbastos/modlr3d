// Created on: 1994-06-17
// Created by: Modeling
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

#ifndef _BRepFilletAPI_MakeFillet_HeaderFile
#define _BRepFilletAPI_MakeFillet_HeaderFile

#include <Standard.hxx>
#include <Standard_DefineAlloc.hxx>
#include <Standard_Handle.hxx>

#include <ChFi3d_FilBuilder.hxx>
#include <TopoDS_Shape.hxx>
#include <TopTools_ShapeMapHasher.hxx>
#include <NCollection_Map.hxx>
#include <BRepFilletAPI_LocalOperation.hxx>
#include <BRepTools_History.hxx>
#include <ChFi3d_FilletShape.hxx>
#include <Standard_Real.hxx>
#include <GeomAbs_Shape.hxx>
#include <gp_Pnt2d.hxx>
#include <NCollection_Array1.hxx>
#include <Standard_Integer.hxx>
#include <NCollection_List.hxx>
#include <ChFiDS_CircSection.hxx>
#include <NCollection_HArray1.hxx>
#include <ChFiDS_ErrorStatus.hxx>
class TopoDS_Shape;
class TopoDS_Edge;
class Law_Function;
class TopoDS_Vertex;
class TopOpeBRepBuild_HBuilder;
class Geom_Surface;

//! Describes functions to build fillets on the broken edges of a shell or solid.
//! A MakeFillet object provides a framework for:
//! -   initializing the construction algorithm with a given shape,
//! -   acquiring the data characterizing the fillets,
//! -   building the fillets and constructing the resulting shape, and
//! -   consulting the result.
class BRepFilletAPI_MakeFillet : public BRepFilletAPI_LocalOperation
{
public:
  DEFINE_STANDARD_ALLOC

  //! Initializes the computation of the fillets.
  //! <FShape> sets the type of fillet surface. The
  //! default value is ChFi3d_Rational (classical nurbs
  //! representation of circles). ChFi3d_QuasiAngular
  //! corresponds to a nurbs representation of circles
  //! which parameterisation matches the circle one.
  //! ChFi3d_Polynomial corresponds to a polynomial
  //! representation of circles.
  Standard_EXPORT BRepFilletAPI_MakeFillet(const TopoDS_Shape&      S,
                                           const ChFi3d_FilletShape FShape = ChFi3d_Rational);

  Standard_EXPORT void SetParams(const double Tang,
                                 const double Tesp,
                                 const double T2d,
                                 const double TApp3d,
                                 const double TolApp2d,
                                 const double Fleche);

  //! Changes the parameters of continiuity
  //! InternalContinuity to produce fillet'surfaces with
  //! an continuity Ci (i=0,1 or 2).
  //! By defaultInternalContinuity = GeomAbs_C1.
  //! AngularTolerance is the G1 tolerance between fillet
  //! and support'faces.
  Standard_EXPORT void SetContinuity(const GeomAbs_Shape InternalContinuity,
                                     const double        AngularTolerance);

  //! Makes the contours added afterwards stop at a vertex where their edge
  //! and the next one turn by the angular tolerance (Tang of SetParams) or
  //! more, although the faces on both sides go on tangentially there, unless
  //! the next edge is one of theThrough (for example the edges to be
  //! filleted). By default a contour follows such edges wherever they turn
  //! by less than a right angle. Where a contour stops so and the faces meet
  //! across a concave crease, the face beyond the crease cuts the fillet.
  //! A contour also goes on into an edge of theThrough whose faces meet at
  //! more than the angular tolerance though within the 0.1 rad that
  //! counts as tangent otherwise.
  Standard_EXPORT void StopChainsAtTurns(
    const NCollection_Map<TopoDS_Shape, TopTools_ShapeMapHasher>& theThrough);

  //! With StopChainsAtTurns: the contours added afterwards also stop at an
  //! end of an edge of theEdges where the next edge is not one of
  //! StopChainsAtTurns' edges, although it continues the edge tangentially;
  //! the fillet ends there, cut by the face beyond the vertex (mitcad#2972).
  Standard_EXPORT void StopChainsAtEndsOf(
    const NCollection_Map<TopoDS_Shape, TopTools_ShapeMapHasher>& theEdges);

  //! The vertices where StopChainsAtTurns stopped a contour. In the result
  //! such a vertex can stay between two pieces of the edge of the face
  //! beyond the crease, which grew up to where it cuts the fillet.
  const NCollection_Map<TopoDS_Shape, TopTools_ShapeMapHasher>& ChainTurnStops() const
  {
    return myBuilder.ChainTurnStops();
  }

  //! Carries the contours of constant radius added so far on across notches
  //! in the rims they round: where a contour ends at a notch whose edges
  //! are not filleted and lie within the fillet's contact on the face the
  //! notch breaks and within the fillet's diameter of the contour's end, and
  //! the edge beyond the notch continues the contour's end
  //! edge (its line or circle, between the same face and a face of the same
  //! surface as the end edge's other face), that edge is added as a contour
  //! of the same radius; the two fillets meet over the notch as one
  //! surface, cut by the notch's faces. Returns the number of contours
  //! added.
  Standard_EXPORT int CarryChainsAcrossNotches();

  //! Adds a fillet contour in the builder (builds a
  //! contour of tangent edges).
  //! The Radius must be set after.
  Standard_EXPORT void Add(const TopoDS_Edge& E) override;

  //! Adds a fillet description in the builder
  //! - builds a contour of tangent edges,
  //! - sets the radius.
  Standard_EXPORT void Add(const double Radius, const TopoDS_Edge& E);

  //! Adds a fillet description in the builder
  //! - builds a contour of tangent edges,
  //! - sets a linear radius evolution law between
  //! the first and last vertex of the spine.
  Standard_EXPORT void Add(const double R1, const double R2, const TopoDS_Edge& E);

  //! Adds a fillet description in the builder
  //! - builds a contour of tangent edges,
  //! - sest the radius evolution law.
  Standard_EXPORT void Add(const occ::handle<Law_Function>& L, const TopoDS_Edge& E);

  //! Adds a fillet description in the builder
  //! - builds a contour of tangent edges,
  //! - sets the radius evolution law interpolating the values
  //! given in the array UandR :
  //!
  //! p2d.X() = relative parameter on the spine [0,1]
  //! p2d.Y() = value of the radius.
  Standard_EXPORT void Add(const NCollection_Array1<gp_Pnt2d>& UandR, const TopoDS_Edge& E);

  //! Sets the parameters of the fillet
  //! along the contour of index IC generated using the Add function
  //! in the internal data structure of
  //! this algorithm, where Radius is the radius of the fillet.
  Standard_EXPORT void SetRadius(const double Radius, const int IC, const int IinC);

  //! Sets the parameters of the fillet
  //! along the contour of index IC generated using the Add function
  //! in the internal data structure of this algorithm, where the radius of the
  //! fillet evolves according to a linear evolution law defined
  //! from R1 to R2, between the first and last vertices of the contour of index IC.
  Standard_EXPORT void SetRadius(const double R1, const double R2, const int IC, const int IinC);

  //! Sets the parameters of the fillet
  //! along the contour of index IC generated using the Add function
  //! in the internal data structure of this algorithm, where the radius of the
  //! fillet evolves according to the evolution law L, between the
  //! first and last vertices of the contour of index IC.
  Standard_EXPORT void SetRadius(const occ::handle<Law_Function>& L, const int IC, const int IinC);

  //! Sets the parameters of the fillet
  //! along the contour of index IC generated using the Add function
  //! in the internal data structure of this algorithm,
  //! where the radius of the fillet evolves according to the evolution law
  //! which interpolates the set of parameter and radius pairs given
  //! in the array UandR as follows:
  //! -   the X coordinate of a point in UandR defines a
  //! relative parameter on the contour (i.e. a parameter between 0 and 1),
  //! -   the Y coordinate of a point in UandR gives the
  //! corresponding value of the radius, and the radius evolves
  //! between the first and last vertices of the contour of index IC.
  Standard_EXPORT void SetRadius(const NCollection_Array1<gp_Pnt2d>& UandR,
                                 const int                           IC,
                                 const int                           IinC);

  //! Erases the radius information on the contour of index
  //! IC in the internal data structure of this algorithm.
  //! Use the SetRadius function to reset this data.
  //! Warning
  //! Nothing is done if IC is outside the bounds of the table of contours.
  Standard_EXPORT void ResetContour(const int IC) override;

  //! Returns true if the radius of the fillet along the contour of index IC
  //! in the internal data structure of this algorithm is constant,
  //! Warning
  //! False is returned if IC is outside the bounds of the table
  //! of contours or if E does not belong to the contour of index IC.
  Standard_EXPORT bool IsConstant(const int IC);

  //! Returns the radius of the fillet along the contour of index IC in the
  //! internal data structure of this algorithm
  //! Warning
  //! -   Use this function only if the radius is constant.
  //! -   -1. is returned if IC is outside the bounds of the
  //! table of contours or if E does not belong to the contour of index IC.
  Standard_EXPORT double Radius(const int IC);

  //! Returns true if the radius of the fillet along the edge E of the
  //! contour of index IC in the internal data structure of
  //! this algorithm is constant.
  //! Warning
  //! False is returned if IC is outside the bounds of the table
  //! of contours or if E does not belong to the contour of index IC.
  Standard_EXPORT bool IsConstant(const int IC, const TopoDS_Edge& E);

  //! Returns the radius of the fillet along the edge E of the contour of index
  //! IC in the internal data structure of this algorithm.
  //! Warning
  //! -   Use this function only if the radius is constant.
  //! -   -1 is returned if IC is outside the bounds of the
  //! table of contours or if E does not belong to the contour of index IC.
  Standard_EXPORT double Radius(const int IC, const TopoDS_Edge& E);

  //! Assigns Radius as the radius of the fillet on the edge E
  Standard_EXPORT void SetRadius(const double Radius, const int IC, const TopoDS_Edge& E);

  Standard_EXPORT void SetRadius(const double Radius, const int IC, const TopoDS_Vertex& V);

  Standard_EXPORT bool GetBounds(const int IC, const TopoDS_Edge& E, double& F, double& L);

  Standard_EXPORT occ::handle<Law_Function> GetLaw(const int IC, const TopoDS_Edge& E);

  Standard_EXPORT void SetLaw(const int                        IC,
                              const TopoDS_Edge&               E,
                              const occ::handle<Law_Function>& L);

  //! Assigns FShape as the type of fillet shape built by this algorithm.
  Standard_EXPORT void SetFilletShape(const ChFi3d_FilletShape FShape);

  //! Returns the type of fillet shape built by this algorithm.
  Standard_EXPORT ChFi3d_FilletShape GetFilletShape() const;

  //! Returns the number of contours generated using the
  //! Add function in the internal data structure of this algorithm.
  Standard_EXPORT int NbContours() const override;

  //! Returns the index of the contour in the internal data
  //! structure of this algorithm which contains the edge E of the shape.
  //! This function returns 0 if the edge E does not belong to any contour.
  //! Warning
  //! This index can change if a contour is removed from the
  //! internal data structure of this algorithm using the function Remove.
  Standard_EXPORT int Contour(const TopoDS_Edge& E) const override;

  //! Returns the number of edges in the contour of index I in
  //! the internal data structure of this algorithm.
  //! Warning
  //! Returns 0 if I is outside the bounds of the table of contours.
  Standard_EXPORT int NbEdges(const int I) const override;

  //! Returns the edge of index J in the contour of index I in
  //! the internal data structure of this algorithm.
  //! Warning
  //! Returns a null shape if:
  //! -   I is outside the bounds of the table of contours, or
  //! -   J is outside the bounds of the table of edges of the index I contour.
  Standard_EXPORT const TopoDS_Edge& Edge(const int I, const int J) const override;

  //! Removes the contour in the internal data structure of
  //! this algorithm which contains the edge E of the shape.
  //! Warning
  //! Nothing is done if the edge E does not belong to the
  //! contour in the internal data structure of this algorithm.
  Standard_EXPORT void Remove(const TopoDS_Edge& E) override;

  //! Returns the length of the contour of index IC in the
  //! internal data structure of this algorithm.
  //! Warning
  //! Returns -1. if IC is outside the bounds of the table of contours.
  Standard_EXPORT double Length(const int IC) const override;

  //! Returns the first vertex of the contour of index IC
  //! in the internal data structure of this algorithm.
  //! Warning
  //! Returns a null shape if IC is outside the bounds of the table of contours.
  Standard_EXPORT TopoDS_Vertex FirstVertex(const int IC) const override;

  //! Returns the last vertex of the contour of index IC
  //! in the internal data structure of this algorithm.
  //! Warning
  //! Returns a null shape if IC is outside the bounds of the table of contours.
  Standard_EXPORT TopoDS_Vertex LastVertex(const int IC) const override;

  //! Returns the curvilinear abscissa of the vertex V on the
  //! contour of index IC in the internal data structure of this algorithm.
  //! Warning
  //! Returns -1. if:
  //! -   IC is outside the bounds of the table of contours, or
  //! -   V is not on the contour of index IC.
  Standard_EXPORT double Abscissa(const int IC, const TopoDS_Vertex& V) const override;

  //! Returns the relative curvilinear abscissa (i.e. between 0
  //! and 1) of the vertex V on the contour of index IC in the
  //! internal data structure of this algorithm.
  //! Warning
  //! Returns -1. if:
  //! -   IC is outside the bounds of the table of contours, or
  //! -   V is not on the contour of index IC.
  Standard_EXPORT double RelativeAbscissa(const int IC, const TopoDS_Vertex& V) const override;

  //! Returns true if the contour of index IC in the internal
  //! data structure of this algorithm is closed and tangential
  //! at the point of closure.
  //! Warning
  //! Returns false if IC is outside the bounds of the table of contours.
  Standard_EXPORT bool ClosedAndTangent(const int IC) const override;

  //! Returns true if the contour of index IC in the internal
  //! data structure of this algorithm is closed.
  //! Warning
  //! Returns false if IC is outside the bounds of the table of contours.
  Standard_EXPORT bool Closed(const int IC) const override;

  //! Builds the fillets on all the contours in the internal data
  //! structure of this algorithm and constructs the resulting shape.
  //! Use the function IsDone to verify that the filleted shape
  //! is built. Use the function Shape to retrieve the filleted shape.
  //! Warning
  //! The construction of fillets implements highly complex
  //! construction algorithms. Consequently, there may be
  //! instances where the algorithm fails, for example if the
  //! data defining the radius of the fillet is not compatible
  //! with the geometry of the initial shape. There is no initial
  //! analysis of errors and they only become evident at the
  //! construction stage.
  //! Additionally, in the current software release, the
  //! following cases are not handled:
  //! -   the end point of the contour is the point of
  //! intersection of 4 or more edges of the shape, or
  //! -   the intersection of the fillet with a face which limits
  //! the contour is not fully contained in this face.
  Standard_EXPORT void Build(
    const Message_ProgressRange& theRange = Message_ProgressRange()) override;

  //! Reinitializes this algorithm, thus canceling the effects of the Build function.
  //! This function allows modifications to be made to the
  //! contours and fillet parameters in order to rebuild the shape.
  Standard_EXPORT void Reset() override;

  //! Returns the internal topology building algorithm.
  Standard_EXPORT occ::handle<TopOpeBRepBuild_HBuilder> Builder() const;

  //! Returns the list of shapes generated from the
  //! shape <EorV>.
  Standard_EXPORT const NCollection_List<TopoDS_Shape>& Generated(
    const TopoDS_Shape& EorV) override;

  //! Returns the list of shapes modified from the shape
  //! <F>.
  Standard_EXPORT const NCollection_List<TopoDS_Shape>& Modified(const TopoDS_Shape& F) override;

  Standard_EXPORT bool IsDeleted(const TopoDS_Shape& F) override;

  //! returns the number of surfaces
  //! after the shape creation.
  Standard_EXPORT int NbSurfaces() const;

  //! Return the faces created for surface <I>.
  Standard_EXPORT const NCollection_List<TopoDS_Shape>& NewFaces(const int I);

  Standard_EXPORT void Simulate(const int IC) override;

  Standard_EXPORT int NbSurf(const int IC) const override;

  Standard_EXPORT occ::handle<NCollection_HArray1<ChFiDS_CircSection>> Sect(
    const int IC,
    const int IS) const override;

  //! Returns the number of contours where the computation
  //! of the fillet failed
  Standard_EXPORT int NbFaultyContours() const;

  //! for each I in [1.. NbFaultyContours] returns the index IC of
  //! the contour where the computation of the fillet failed.
  //! the method NbEdges(IC) gives the number of edges in the contour IC
  //! the method Edge(IC,ie) gives the edge number ie of the contour IC
  Standard_EXPORT int FaultyContour(const int I) const;

  //! returns the number of surfaces which have been
  //! computed on the contour IC
  Standard_EXPORT int NbComputedSurfaces(const int IC) const;

  //! returns the surface number IS concerning the contour IC
  Standard_EXPORT occ::handle<Geom_Surface> ComputedSurface(const int IC, const int IS) const;

  //! returns the number of vertices where the computation failed
  Standard_EXPORT int NbFaultyVertices() const;

  //! returns the vertex where the computation failed
  Standard_EXPORT TopoDS_Vertex FaultyVertex(const int IV) const;

  //! returns true if a part of the result has been computed
  //! if the filling in a corner failed a shape with a hole is returned
  Standard_EXPORT bool HasResult() const;

  //! if (HasResult()) returns the partial result
  Standard_EXPORT TopoDS_Shape BadShape() const;

  //! returns the status concerning the contour IC in case of error
  //! ChFiDS_Ok : the computation is Ok
  //! ChFiDS_StartsolFailure : the computation can't start, perhaps the
  //! the radius is too big
  //! ChFiDS_TwistedSurface : the computation failed because of a twisted
  //! surface
  //! ChFiDS_WalkingFailure : there is a problem in the walking
  //! ChFiDS_Error: other error different from above
  Standard_EXPORT ChFiDS_ErrorStatus StripeStatus(const int IC) const;

  //! Where the computation stopped when it is not done: a contour's blend
  //! (no start, a walk between two faces or rolling on an edge, a twisted
  //! surface, another failure), blends of contours overlapping or crossing
  //! on a face computed again, blends of two contours intersecting each
  //! other, a corner, a corner built in part only, or blends that the
  //! body could not be rebuilt with.
  ChFi3d_Builder::FailureKind Failure() const { return myBuilder.Failure(); }

  //! The contour (its index IC) the computation stopped at; 0 for none or
  //! a corner.
  int FailedContour() const { return myBuilder.FailedContour(); }

  //! The corner the computation failed to build at faulty vertex IV (as
  //! FaultyVertex(IV); ChFi3d_Builder::CornerKind, Corner_None out of
  //! range), how many blends end or meet there, how many sharp edges meet
  //! there, and the message of the exception it failed with (empty for
  //! none).
  ChFi3d_Builder::CornerKind FailedCorner(const int IV) const { return myBuilder.FailedCorner(IV); }

  int FailedCornerBlends(const int IV) const { return myBuilder.FailedCornerBlends(IV); }

  int FailedCornerEdges(const int IV) const { return myBuilder.FailedCornerEdges(IV); }

  TCollection_AsciiString FailedCornerMessage(const int IV) const { return myBuilder.FailedCornerMessage(IV); }

private:
  //! Where the computation failed only at vertices where a rounding meets
  //! the mouth of a slot whose rounded end touches the top face along a
  //! crest line (mitcad#1204): rounds the body with the slots' slabs cut
  //! out, then puts the slabs back, the roundings prolonged across them and
  //! the slots' ends grown up to them. True when it built the result.
  bool BuildOverSlotMouths();

  ChFi3d_FilBuilder                                      myBuilder;
  NCollection_Map<TopoDS_Shape, TopTools_ShapeMapHasher> myMap;
  //! The history of BuildOverSlotMouths' result, null otherwise.
  occ::handle<BRepTools_History> mySlotMouthHistory;
};

#endif // _BRepFilletAPI_MakeFillet_HeaderFile
